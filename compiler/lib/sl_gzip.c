/* The C half of `import std/gzip`: RFC 1952 around RFC 1951. */
#include "sl_gzip.h"
#include "sl_crc32.h"

#include <pthread.h>
#include <setjmp.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { MAX_BITS = 15, MAX_LENGTHS = 288, MAX_DISTANCES = 30, FAST_BITS = 10, PAUSE_ROOM = 258 + 8 };

static const short length_base[29] = {3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258};
static const short length_extra[29] = {0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0};
static const short distance_base[30] = {1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577};
static const short distance_extra[30] = {0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13};
static const short order[19] = {16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15};

typedef struct Inflate {
    const unsigned char *in;
    size_t in_size, in_at;
    uint64_t held; /* bits taken from `in` and not used yet */
    int held_count;
    unsigned char *out;
    size_t out_size, out_capacity, limit;
    size_t start; /* where in `out` this gzip member's output starts: a match can't reach before it, into another member's */
    const char *error;
    bool too_large;
    bool last; /* a piece at a time: no more input is coming */
    jmp_buf stop;
} Inflate;

typedef struct Huffman {
    short count[MAX_BITS + 1], symbol[MAX_LENGTHS];
    bool empty; /* no codes at all, as a block with no matches may have for its distances */
    uint16_t fast[1 << FAST_BITS]; /* by the next bits: a symbol shifted up four plus its code's length, or 0 for a code too long for this table */
} Huffman;

__attribute__((noreturn)) static void give_up(Inflate *s, const char *why) {
    s->error = why;
    longjmp(s->stop, 1);
}

/* Fills `held` as far as the input goes. With room to read a whole word that's one load, and what's beyond the count is real input, so the next fill can lay the same bits over it. */
static inline void refill(Inflate *s) {
    if (s->in_size - s->in_at >= 8) {
        uint64_t word;
        memcpy(&word, s->in + s->in_at, sizeof word);
        s->held |= word << s->held_count;
        s->in_at += (size_t)((63 - s->held_count) >> 3);
        s->held_count |= 56;
        return;
    }
    while (s->held_count <= 56 && s->in_at < s->in_size) {
        s->held |= (uint64_t)s->in[s->in_at++] << s->held_count;
        s->held_count += 8;
    }
}

static inline uint32_t next_bits(Inflate *s, int need) {
    if (s->held_count < need) {
        refill(s);
        if (s->held_count < need) give_up(s, "it ends too soon");
    }
    const uint32_t value = (uint32_t)(s->held & ((1u << need) - 1));
    s->held >>= need;
    s->held_count -= need;
    return value;
}

__attribute__((noinline)) static int slow_symbol(Inflate *s, const Huffman *h) {
    if (h->empty) give_up(s, "a code in it means nothing");
    int code = 0, first = 0, index = 0;
    for (int length = 1; length <= MAX_BITS; length++) {
        code |= (int)next_bits(s, 1);
        const int count = h->count[length];
        if (code - count < first) return h->symbol[index + (code - first)];
        index += count;
        first += count;
        first <<= 1;
        code <<= 1;
    }
    give_up(s, "a code in it means nothing");
}

static inline int next_symbol(Inflate *s, const Huffman *h) {
    if (s->held_count < MAX_BITS) refill(s);
    const int entry = h->fast[s->held & ((1u << FAST_BITS) - 1)];
    if (entry && (entry & 15) <= s->held_count) {
        s->held >>= entry & 15;
        s->held_count -= entry & 15;
        return entry >> 4;
    }
    return slow_symbol(s, h);
}

/* What's left of the code space: below 0 if too many codes were claimed, and 0 if it's all used, or if there are no codes at all. With none, any symbol read
 * is refused: `fast` is cleared first, so what a table on the stack held, or what the last block's table was, is never read as this one. */
static int build(Huffman *h, const short *lengths, int n) {
    short offsets[MAX_BITS + 1];
    memset(h->count, 0, sizeof h->count);
    for (int i = 0; i < n; i++) h->count[lengths[i]]++;
    memset(h->fast, 0, sizeof h->fast);
    h->empty = h->count[0] == n;
    if (h->empty) return 0;
    int left = 1;
    for (int length = 1; length <= MAX_BITS; length++) {
        left <<= 1;
        left -= h->count[length];
        if (left < 0) return left;
    }
    offsets[1] = 0;
    for (int length = 1; length < MAX_BITS; length++) offsets[length + 1] = (short)(offsets[length] + h->count[length]);
    for (int i = 0; i < n; i++) {
        if (lengths[i] != 0) h->symbol[offsets[lengths[i]]++] = (short)i;
    }
    int next[MAX_BITS + 2];
    next[1] = 0;
    for (int length = 1; length <= MAX_BITS; length++) next[length + 1] = (next[length] + h->count[length]) << 1;
    for (int i = 0; i < n; i++) {
        const int length = lengths[i];
        if (length == 0) continue;
        const int code = next[length]++;
        if (length > FAST_BITS) continue;
        int reversed = 0;
        for (int bit = 0; bit < length; bit++) reversed |= (code >> bit & 1) << (length - 1 - bit);
        for (int at = reversed; at < 1 << FAST_BITS; at += 1 << length) h->fast[at] = (uint16_t)(i << 4 | length);
    }
    return left;
}

/* Back to the first unused whole byte, so what comes next can be read from `in` directly. */
static void to_whole_byte(Inflate *s) {
    s->in_at -= (size_t)(s->held_count >> 3);
    s->held = 0;
    s->held_count = 0;
}

static void reserve(Inflate *s, size_t more) {
    if (more > s->limit - s->out_size) {
        s->too_large = true;
        give_up(s, "it comes to too much");
    }
    if (s->out_size + more <= s->out_capacity) return;
    size_t capacity = s->out_capacity ? s->out_capacity * 2 : 64 * 1024;
    if (capacity < s->out_size + more) capacity = s->out_size + more;
    if (capacity > s->limit) capacity = s->limit;
    unsigned char *grown = realloc(s->out, capacity + 1);
    if (!grown) give_up(s, "there's not enough memory for it");
    s->out = grown;
    s->out_capacity = capacity;
}

static void stored_block(Inflate *s) {
    to_whole_byte(s);
    if (s->in_size - s->in_at < 4) give_up(s, "it ends too soon");
    const size_t length = (size_t)s->in[s->in_at] | (size_t)s->in[s->in_at + 1] << 8;
    if ((s->in[s->in_at + 2] ^ 0xFF) != s->in[s->in_at] || (s->in[s->in_at + 3] ^ 0xFF) != s->in[s->in_at + 1]) give_up(s, "a stored block's length is wrong");
    s->in_at += 4;
    if (s->in_size - s->in_at < length) give_up(s, "it ends too soon");
    reserve(s, length);
    if (length) memcpy(s->out + s->out_size, s->in + s->in_at, length);
    s->out_size += length;
    s->in_at += length;
}

/* To the end of the block, which is true. When `pausing`, it stops before a symbol that might not have its input or its room yet, and that's false. */
static inline __attribute__((always_inline)) bool coded(Inflate *s, const Huffman *lengths, const Huffman *distances, const bool pausing) {
    for (;;) {
        if (pausing && (s->out_capacity - s->out_size < PAUSE_ROOM || (!s->last && s->in_size - s->in_at < 8))) return false;
        int symbol = next_symbol(s, lengths);
        if (symbol < 256) {
            if (s->out_size == s->out_capacity) reserve(s, 1);
            s->out[s->out_size++] = (unsigned char)symbol;
            continue;
        }
        if (symbol == 256) return true;
        symbol -= 257;
        if (symbol >= 29) give_up(s, "a length in it means nothing");
        const size_t length = (size_t)length_base[symbol] + next_bits(s, length_extra[symbol]);
        const int code = next_symbol(s, distances);
        if (code >= MAX_DISTANCES) give_up(s, "a distance in it means nothing");
        const size_t distance = (size_t)distance_base[code] + next_bits(s, distance_extra[code]);
        if (distance > s->out_size - s->start) give_up(s, "it refers to before its start");
        if (s->out_capacity - s->out_size < length + 8) reserve(s, length);
        unsigned char *to = s->out + s->out_size;
        const unsigned char *from = to - distance;
        s->out_size += length;
        if (distance >= 8 && s->out_capacity - s->out_size >= 8) { /* the capacity's checked after moving on, so there's a word's room past the end */
            for (const unsigned char *end = to + length; to < end; to += 8, from += 8) memcpy(to, from, 8);
        } else {
            for (size_t i = 0; i < length; i++) to[i] = from[i]; /* one at a time, as the source can be what's just been written */
        }
    }
}

static void coded_block(Inflate *s, const Huffman *lengths, const Huffman *distances) { coded(s, lengths, distances, false); }

static void fixed_tables(Huffman *lengths, Huffman *distances) {
    short sizes[MAX_LENGTHS];
    int i = 0;
    for (; i < 144; i++) sizes[i] = 8;
    for (; i < 256; i++) sizes[i] = 9;
    for (; i < 280; i++) sizes[i] = 7;
    for (; i < 288; i++) sizes[i] = 8;
    build(lengths, sizes, 288);
    for (i = 0; i < MAX_DISTANCES; i++) sizes[i] = 5;
    build(distances, sizes, MAX_DISTANCES);
}

static void fixed_block(Inflate *s) {
    static _Thread_local Huffman lengths, distances;
    static _Thread_local bool built;
    if (!built) {
        fixed_tables(&lengths, &distances);
        built = true;
    }
    coded_block(s, &lengths, &distances);
}

/* A dynamic block's two codes, read from its start. */
static void dynamic_tables(Inflate *s, Huffman *lengths, Huffman *distances) {
    const int literal_count = (int)next_bits(s, 5) + 257, distance_count = (int)next_bits(s, 5) + 1, code_count = (int)next_bits(s, 4) + 4;
    if (literal_count > 286 || distance_count > MAX_DISTANCES) give_up(s, "it has too many codes");
    short sizes[MAX_LENGTHS + MAX_DISTANCES] = {0};
    for (int i = 0; i < code_count; i++) sizes[order[i]] = (short)next_bits(s, 3);
    if (build(lengths, sizes, 19) != 0 || lengths->empty) give_up(s, "its table of codes is wrong"); /* with no codes, no length could be read */
    int at = 0;
    while (at < literal_count + distance_count) {
        const int symbol = next_symbol(s, lengths);
        if (symbol < 16) {
            sizes[at++] = (short)symbol;
            continue;
        }
        short repeated = 0;
        int times;
        if (symbol == 16) {
            if (at == 0) give_up(s, "its table of codes repeats nothing");
            repeated = sizes[at - 1];
            times = 3 + (int)next_bits(s, 2);
        } else if (symbol == 17) {
            times = 3 + (int)next_bits(s, 3);
        } else {
            times = 11 + (int)next_bits(s, 7);
        }
        if (at + times > literal_count + distance_count) give_up(s, "its table of codes is too long");
        while (times--) sizes[at++] = repeated;
    }
    if (sizes[256] == 0) give_up(s, "it has no end of block");
    int left = build(lengths, sizes, literal_count);
    if (left != 0 && (left < 0 || literal_count - lengths->count[0] != 1 || lengths->count[1] != 1)) give_up(s, "its literal codes are wrong");
    left = build(distances, sizes + literal_count, distance_count);
    if (left != 0 && (left < 0 || distance_count - distances->count[0] != 1 || distances->count[1] != 1)) give_up(s, "its distance codes are wrong");
}

static void dynamic_block(Inflate *s) {
    Huffman lengths, distances;
    dynamic_tables(s, &lengths, &distances);
    coded_block(s, &lengths, &distances);
}

static void inflate_stream(Inflate *s) {
    s->held = 0;
    s->held_count = 0;
    bool last;
    do {
        last = next_bits(s, 1) != 0;
        const uint32_t type = next_bits(s, 2);
        if (type == 0) stored_block(s);
        else if (type == 1) fixed_block(s);
        else if (type == 2) dynamic_block(s);
        else give_up(s, "a block's type means nothing");
    } while (!last);
    to_whole_byte(s);
}

static uint32_t crc32_more(uint32_t so_far, const unsigned char *data, size_t size) { return sl_crc32(0, so_far, data, size); }

static void skip_text(Inflate *s) { /* a name or a comment: up to a NUL */
    while (s->in_at < s->in_size && s->in[s->in_at++] != 0) {}
}

static void read_member(Inflate *s) {
    const size_t have = s->in_size - s->in_at;
    if (have == 0 || s->in[s->in_at] != 0x1F || (have >= 2 && s->in[s->in_at + 1] != 0x8B)) give_up(s, "it isn't gzip");
    if (have < 10) give_up(s, "it ends too soon"); /* as `gzip_head` says it */
    if (s->in[s->in_at + 2] != 8) give_up(s, "it's compressed some way other than deflate");
    const unsigned char flags = s->in[s->in_at + 3];
    if (flags & 0xE0) give_up(s, "its header has flags that mean nothing");
    s->in_at += 10;
    if (flags & 4) { /* FEXTRA */
        if (s->in_size - s->in_at < 2) give_up(s, "it ends too soon");
        const size_t extra = (size_t)s->in[s->in_at] | (size_t)s->in[s->in_at + 1] << 8;
        s->in_at += 2;
        if (s->in_size - s->in_at < extra) give_up(s, "it ends too soon");
        s->in_at += extra;
    }
    if (flags & 8) skip_text(s);
    if (flags & 16) skip_text(s);
    if (flags & 2) {
        if (s->in_size - s->in_at < 2) give_up(s, "it ends too soon");
        s->in_at += 2;
    }
    const size_t started = s->start = s->out_size;
    inflate_stream(s);
    if (s->in_size - s->in_at < 8) give_up(s, "it ends too soon");
    const unsigned char *t = s->in + s->in_at;
    const uint32_t crc = (uint32_t)t[0] | (uint32_t)t[1] << 8 | (uint32_t)t[2] << 16 | (uint32_t)t[3] << 24;
    const uint32_t size = (uint32_t)t[4] | (uint32_t)t[5] << 8 | (uint32_t)t[6] << 16 | (uint32_t)t[7] << 24;
    s->in_at += 8;
    if (crc != crc32_more(0, s->out ? s->out + started : (const unsigned char *)"", s->out_size - started)) give_up(s, "its checksum is wrong");
    if (size != (uint32_t)(s->out_size - started)) give_up(s, "its length is wrong");
}

static void decompress_job(void *arg) {
    Inflate *s = arg;
    if (setjmp(s->stop)) return;
    do read_member(s);
    while (s->in_at < s->in_size);
}

static _Thread_local bool last_too_large;
static _Thread_local char last_error[128];

SlString *sl_gzip_decompress(const SlString *data, int64_t limit) {
    Inflate s = {.in = (const unsigned char *)data->bytes, .in_size = (size_t)data->len, .limit = limit < 0 ? 0 : (size_t)limit};
    sl_blocking(decompress_job, &s);
    if (s.error) {
        last_too_large = s.too_large;
        snprintf(last_error, sizeof last_error, "%s", s.error);
        free(s.out);
        return NULL;
    }
    if (!s.out) return sl_string_copy("", 0);
    s.out[s.out_size] = 0;
    return sl_string_take((char *)s.out, (int64_t)s.out_size);
}

bool sl_gzip_too_large(void) { return last_too_large; }
SlString *sl_gzip_error(void) { return sl_string_copy(last_error, (int64_t)strlen(last_error)); }

/*
 * A piece at a time, for what doesn't fit in memory. The same blocks and codes as above, stopped between symbols when the input or the room for output runs low, with what's needed to go
 * on kept here: the codes, the last 32 KiB of output, and the input not used yet. Output is handed over at most `STREAM_PIECE` or so at a time.
 */
enum { STREAM_WINDOW = 32768, STREAM_PIECE = 65536, BLOCK_HEAD_MOST = 640, GZIP_HEAD_MOST = 1 << 17 };
typedef enum Stage { AT_HEAD, AT_BLOCK, AT_STORED, AT_CODED, AT_TAIL, AT_END } Stage;

struct SlInflater {
    Inflate s;
    Huffman lengths, distances;
    unsigned char *in;
    size_t in_capacity, stored_left, emitted, summed;
    uint64_t member_size;
    uint32_t crc, adler;
    Stage stage;
    int wrap;
    bool last_block, failed, any_member;
    unsigned char out[STREAM_WINDOW + STREAM_PIECE + PAUSE_ROOM + 8];
};

SlInflater *sl_inflate_new(int64_t wrap) {
    SlInflater *z = calloc(1, sizeof *z);
    if (!z) abort();
    z->wrap = (int)wrap;
    z->adler = 1;
    z->s.in = (const unsigned char *)""; /* until something's fed: the header's reader adds `in_at` to it, and NULL + 0 is undefined before C23 */
    z->s.out = z->out;
    z->s.out_capacity = z->s.limit = sizeof z->out;
    return z;
}

void sl_inflate_free(SlInflater *z) {
    free(z->in);
    free(z);
}

void sl_inflate_feed(SlInflater *z, const SlString *data) {
    Inflate *s = &z->s;
    const size_t left = s->in_size - s->in_at, more = (size_t)data->len;
    if (left + more + 8 > z->in_capacity) {
        unsigned char *grown = malloc(left + more + 8);
        if (!grown) abort();
        if (left) memcpy(grown, z->in + s->in_at, left);
        free(z->in);
        z->in = grown;
        z->in_capacity = left + more + 8;
    } else if (left) {
        memmove(z->in, z->in + s->in_at, left);
    }
    if (more) memcpy(z->in + left, data->bytes, more);
    s->in = z->in;
    s->in_at = 0;
    s->in_size = left + more;
}

/* A member's header, as `read_member` checks it: how long it is, or 0 if it isn't all here yet. */
static size_t gzip_head(Inflate *s, size_t have) {
    const unsigned char *p = s->in + s->in_at;
    if ((have >= 1 && p[0] != 0x1F) || (have >= 2 && p[1] != 0x8B)) give_up(s, "it isn't gzip");
    if (have < 10) return 0;
    if (p[2] != 8) give_up(s, "it's compressed some way other than deflate");
    if (p[3] & 0xE0) give_up(s, "its header has flags that mean nothing");
    size_t at = 10;
    if (p[3] & 4) {
        if (have - at < 2) return 0;
        const size_t extra = (size_t)p[at] | (size_t)p[at + 1] << 8;
        at += 2;
        if (have - at < extra) return 0;
        at += extra;
    }
    for (int flag = 8; flag <= 16; flag <<= 1) {
        if (!(p[3] & flag)) continue;
        const unsigned char *end = memchr(p + at, 0, have - at);
        if (!end) return 0;
        at = (size_t)(end - p) + 1;
    }
    if (p[3] & 2) {
        if (have - at < 2) return 0;
        at += 2;
    }
    return at;
}

static uint32_t adler32_more(uint32_t so_far, const unsigned char *data, size_t size) {
    uint32_t a = so_far & 0xFFFF, b = so_far >> 16;
    while (size) {
        const size_t run = size < 5552 ? size : 5552; /* the most that can be added before either sum could wrap */
        for (size_t i = 0; i < run; i++) {
            a += data[i];
            b += a;
        }
        a %= 65521;
        b %= 65521;
        data += run;
        size -= run;
    }
    return b << 16 | a;
}

/* What's been made since the last time, into the member's checksum and length. */
static void stream_sum(SlInflater *z) {
    const size_t more = z->s.out_size - z->summed;
    if (z->wrap == 1 && more) z->crc = crc32_more(z->crc, z->out + z->summed, more);
    if (z->wrap == 2 && more) z->adler = adler32_more(z->adler, z->out + z->summed, more);
    z->member_size += more;
    z->summed = z->s.out_size;
}

static void stream_run(SlInflater *z) {
    Inflate *s = &z->s;
    if (setjmp(s->stop)) {
        z->failed = true;
        return;
    }
    for (;;) {
        const size_t have = s->in_size - s->in_at;
        if (z->stage == AT_HEAD) {
            if (z->wrap == 0) {
                z->stage = AT_BLOCK;
                continue;
            }
            if (z->wrap == 2) { /* RFC 1950: the method and window, then flags that make the two a multiple of 31 */
                const unsigned char *p = s->in + s->in_at;
                if (have < 2) {
                    if (s->last) give_up(s, have ? "it ends too soon" : "it isn't zlib");
                    return;
                }
                if ((p[0] & 0x0F) != 8 || p[0] >> 4 > 7 || (p[0] << 8 | p[1]) % 31 != 0) give_up(s, "it isn't zlib");
                if (p[1] & 0x20) give_up(s, "it needs a dictionary that isn't here");
                s->in_at += 2;
                z->stage = AT_BLOCK;
                continue;
            }
            if (!have && z->any_member) {
                if (s->last) z->stage = AT_END;
                return;
            }
            const size_t head = gzip_head(s, have);
            if (!head) {
                if (s->last) give_up(s, have ? "it ends too soon" : "it isn't gzip");
                if (have > GZIP_HEAD_MOST) give_up(s, "its header is too long");
                return;
            }
            s->in_at += head;
            s->start = s->out_size;
            z->stage = AT_BLOCK;
        } else if (z->stage == AT_BLOCK) {
            if (!s->last && have < BLOCK_HEAD_MOST) break;
            z->last_block = next_bits(s, 1) != 0;
            const uint32_t type = next_bits(s, 2);
            if (type == 0) {
                to_whole_byte(s);
                if (s->in_size - s->in_at < 4) give_up(s, "it ends too soon");
                const unsigned char *p = s->in + s->in_at;
                if ((p[2] ^ 0xFF) != p[0] || (p[3] ^ 0xFF) != p[1]) give_up(s, "a stored block's length is wrong");
                z->stored_left = (size_t)p[0] | (size_t)p[1] << 8;
                s->in_at += 4;
                z->stage = AT_STORED;
            } else if (type == 1) {
                fixed_tables(&z->lengths, &z->distances);
                z->stage = AT_CODED;
            } else if (type == 2) {
                dynamic_tables(s, &z->lengths, &z->distances);
                z->stage = AT_CODED;
            } else {
                give_up(s, "a block's type means nothing");
            }
        } else if (z->stage == AT_STORED || z->stage == AT_CODED) {
            if (z->stage == AT_STORED) {
                size_t count = z->stored_left;
                if (count > have) count = have;
                if (count > s->out_capacity - s->out_size) count = s->out_capacity - s->out_size;
                if (count) memcpy(s->out + s->out_size, s->in + s->in_at, count);
                s->out_size += count;
                s->in_at += count;
                z->stored_left -= count;
                if (z->stored_left) {
                    if (s->last && !have) give_up(s, "it ends too soon");
                    return;
                }
            } else if (!coded(s, &z->lengths, &z->distances, true)) {
                break;
            }
            z->stage = AT_BLOCK;
            if (z->last_block) {
                to_whole_byte(s);
                z->stage = z->wrap ? AT_TAIL : AT_END;
            }
        } else if (z->stage == AT_TAIL) {
            if (have < (z->wrap == 2 ? 4u : 8u)) {
                if (s->last) give_up(s, "it ends too soon");
                return;
            }
            stream_sum(z);
            const unsigned char *t = s->in + s->in_at;
            if (z->wrap == 2) {
                if (z->adler != ((uint32_t)t[0] << 24 | (uint32_t)t[1] << 16 | (uint32_t)t[2] << 8 | (uint32_t)t[3])) give_up(s, "its checksum is wrong");
                s->in_at += 4;
                z->stage = AT_END;
                continue;
            }
            if (z->crc != ((uint32_t)t[0] | (uint32_t)t[1] << 8 | (uint32_t)t[2] << 16 | (uint32_t)t[3] << 24)) give_up(s, "its checksum is wrong");
            if ((uint32_t)z->member_size != ((uint32_t)t[4] | (uint32_t)t[5] << 8 | (uint32_t)t[6] << 16 | (uint32_t)t[7] << 24)) give_up(s, "its length is wrong");
            s->in_at += 8;
            z->crc = 0;
            z->member_size = 0;
            z->any_member = true;
            z->stage = AT_HEAD;
        } else {
            return;
        }
    }
    /* Stopped with bits in hand: the whole bytes among them go back, so what's left of the input is from `in_at` on. */
    s->in_at -= (size_t)(s->held_count >> 3);
    s->held_count &= 7;
    s->held &= (1u << s->held_count) - 1;
}

SlString *sl_inflate_next(SlInflater *z, bool last) {
    Inflate *s = &z->s;
    if (!z->failed) {
        if (s->out_size > STREAM_WINDOW) {
            const size_t dropped = s->out_size - STREAM_WINDOW;
            memmove(z->out, z->out + dropped, STREAM_WINDOW);
            s->start = s->start > dropped ? s->start - dropped : 0;
            s->out_size = z->emitted = z->summed = STREAM_WINDOW;
        }
        s->out_capacity = s->out_size + STREAM_PIECE + PAUSE_ROOM + 8; /* so a piece is never much over `STREAM_PIECE`, the first one included */
        s->last = last;
        stream_run(z);
    }
    if (z->failed) {
        last_too_large = false;
        snprintf(last_error, sizeof last_error, "%s", s->error);
        return NULL;
    }
    stream_sum(z);
    SlString *piece = sl_string_copy((const char *)z->out + z->emitted, (int64_t)(s->out_size - z->emitted));
    z->emitted = s->out_size;
    return piece;
}

bool sl_inflate_done(SlInflater *z) { return z->stage == AT_END; }
int64_t sl_inflate_unused(SlInflater *z) { return (int64_t)(z->s.in_size - z->s.in_at); }
int64_t sl_gzip_adler(int64_t so_far, const SlString *data) { return (int64_t)adler32_more((uint32_t)so_far, (const unsigned char *)data->bytes, (size_t)data->len); }

/*
 * Compressing. Each piece is compressed alone, matching only within itself, and ends on a whole byte, so only a checksum and a count are kept between pieces, however many streams are
 * open. JSON repeats itself within a few rows, so losing the previous piece costs little. The tables are only needed during a call, which doesn't give way, so each thread has one set.
 *
 * Matches are found by a hash of four bytes with a chain of earlier places. Three-byte matches would need their own table, and compress JSON and logs worse, spending a length and distance
 * to save little. This assumes little-endian, as everything Sloppy runs on is.
 */
enum { MAX_PIECE = 65535, FIRST_FOUND = 4, MAX_MATCH = 258, WINDOW = 32768, HASH_BITS = 15, MAX_CHAIN = 32, LAZY_CHAIN = 16, NICE_LENGTH = 64, SKIP_AFTER = 7, BLOCKING_FROM = 256 * 1024, LITERALS = 286, CODE_SYMBOLS = 19 };

typedef struct Token { /* literal bytes, then a match */
    uint32_t literals;
    uint16_t length, distance;
} Token;

typedef struct Deflate {
    uint16_t head[1 << HASH_BITS]; /* the last place each hash was seen, plus one */
    uint16_t prev[MAX_PIECE + 1];  /* the place before that with the same hash, also plus one */
    Token tokens[MAX_PIECE / FIRST_FOUND + 2];
    int token_count;
    uint32_t literal_freq[LITERALS], distance_freq[MAX_DISTANCES];
    unsigned char *out;
    size_t out_size;
} Deflate;

static inline uint32_t load32(const unsigned char *p) {
    uint32_t v;
    memcpy(&v, p, sizeof v);
    return v;
}

static inline uint64_t load64(const unsigned char *p) {
    uint64_t v;
    memcpy(&v, p, sizeof v);
    return v;
}

static inline int same_bytes(const unsigned char *a, const unsigned char *b, int limit) {
    int same = 0;
    while (limit - same >= 8) {
        const uint64_t differ = load64(a + same) ^ load64(b + same);
        if (differ) return same + (__builtin_ctzll(differ) >> 3);
        same += 8;
    }
    while (same < limit && a[same] == b[same]) same++;
    return same;
}

static const unsigned char LENGTH_SLOT[MAX_MATCH + 1] = {
    [3] = 0,          [4] = 1,          [5] = 2,          [6] = 3,          [7] = 4,          [8] = 5,          [9] = 6,          [10] = 7,
    [11 ... 12] = 8,  [13 ... 14] = 9,  [15 ... 16] = 10, [17 ... 18] = 11, [19 ... 22] = 12, [23 ... 26] = 13, [27 ... 30] = 14, [31 ... 34] = 15,
    [35 ... 42] = 16, [43 ... 50] = 17, [51 ... 58] = 18, [59 ... 66] = 19, [67 ... 82] = 20, [83 ... 98] = 21, [99 ... 114] = 22, [115 ... 130] = 23,
    [131 ... 162] = 24, [163 ... 194] = 25, [195 ... 226] = 26, [227 ... 257] = 27, [258] = 28,
};

static inline int distance_code(int distance) {
    const int past = distance - 1;
    if (past < 4) return past;
    const int top = 31 - __builtin_clz((unsigned)past);
    return 2 * top + (past >> (top - 1) & 1);
}

static inline void remember(Deflate *d, const unsigned char *data, int at, int shift) {
    const uint32_t hash = load32(data + at) * 2654435761u >> shift;
    d->prev[at] = d->head[hash];
    d->head[hash] = (uint16_t)(at + 1);
}

/* The longest match at `at` that's longer than `best`, or 0 if there's none. Also adds `at` to the tables. A second look, with something already found, needn't try as hard. */
static inline int longest_match(Deflate *d, const unsigned char *data, int size, int at, int best, int shift, int *distance) {
    const unsigned char *here = data + at;
    const uint32_t word = load32(here), hash = word * 2654435761u >> shift;
    int candidate = d->head[hash];
    d->prev[at] = (uint16_t)candidate;
    d->head[hash] = (uint16_t)(at + 1);
    const int limit = size - at < MAX_MATCH ? size - at : MAX_MATCH, floor = best;
    if (best >= limit) return 0;
    for (int chain = floor >= FIRST_FOUND ? LAZY_CHAIN : MAX_CHAIN; candidate && chain > 0; chain--, candidate = d->prev[candidate - 1]) {
        const unsigned char *from = data + candidate - 1;
        if (here - from > WINDOW) break;
        if (best < FIRST_FOUND ? load32(from) != word : load32(from + best - 3) != load32(here + best - 3)) continue;
        const int length = same_bytes(from, here, limit);
        if (length > best) {
            best = length;
            *distance = (int)(here - from);
            if (best >= NICE_LENGTH || best == limit) break;
        }
    }
    return best > floor ? best : 0;
}

static inline int top_bit(int value) { return 31 - __builtin_clz((unsigned)value); }

static inline void add_token(Deflate *d, int literals, int length, int distance) {
    d->tokens[d->token_count++] = (Token){(uint32_t)literals, (uint16_t)length, (uint16_t)distance};
    d->literal_freq[257 + LENGTH_SLOT[length]]++;
    d->distance_freq[distance_code(distance)]++;
}

static void find_tokens(Deflate *d, const unsigned char *data, int size, int shift) {
    const int last = size - 4; /* a hash needs four bytes */
    int at = 0, literals_from = 0;
    while (at <= last) {
        int distance = 0, length = longest_match(d, data, size, at, FIRST_FOUND - 1, shift, &distance);
        if (!length) {
            at += 1 + ((at - literals_from) >> SKIP_AFTER); /* nothing has matched for a long while, so this likely won't compress, and there's no reason to look at every byte */
            continue;
        }
        int taken = at + 1; /* how far the tables have got */
        while (length < NICE_LENGTH && at + 1 <= last) { /* something better may start at the next byte */
            int next_distance = 0;
            const int next = longest_match(d, data, size, at + 1, length, shift, &next_distance);
            taken = at + 2;
            if (!next || 4 * (next - length) + top_bit(distance) - top_bit(next_distance) <= 2) break;
            at++;
            length = next;
            distance = next_distance;
        }
        add_token(d, at - literals_from, length, distance);
        const int stop = at + length < last + 1 ? at + length : last + 1;
        for (; taken < stop; taken++) remember(d, data, taken, shift);
        at += length;
        literals_from = at;
    }
    int from = 0; /* what's between matches, counted here so that a run of them is one loop */
    for (int t = 0; t < d->token_count; t++) {
        for (uint32_t i = 0; i < d->tokens[t].literals; i++) d->literal_freq[data[from + i]]++;
        from += (int)d->tokens[t].literals + d->tokens[t].length;
    }
    for (int i = from; i < size; i++) d->literal_freq[data[i]]++;
    d->tokens[d->token_count] = (Token){(uint32_t)(size - from), 0, 0};
    d->literal_freq[256]++;
}

/*
 * Huffman code lengths of at most `limit`, with counts sorted and then worked out in place as Moffat and Katajainen do. A code that's too deep has its deepest symbols moved up and something
 * shallower moved down to make room, which costs a fraction of a bit on rare symbols and is itself rare.
 */
static void code_lengths(uint32_t *freq, int n, int limit, unsigned char *lengths) {
    uint32_t keys[LITERALS], swap[LITERALS], weight[LITERALS];
    int used = 0;
    for (int i = 0; i < n; i++) used += freq[i] != 0;
    for (int i = 0; i < n && used < 2; i++) { /* a decoder wants a complete code, which takes at least two symbols */
        if (!freq[i]) {
            freq[i] = 1;
            used++;
        }
    }
    int count = 0;
    for (int i = 0; i < n; i++) {
        lengths[i] = 0;
        if (freq[i]) keys[count++] = freq[i] << 9 | (uint32_t)i;
    }
    for (int shift = 9; shift <= 18; shift += 9) { /* radix, in two passes, as a count fits in 17 bits */
        int start[512] = {0};
        for (int i = 0; i < count; i++) start[keys[i] >> shift & 511]++;
        for (int i = 0, sum = 0; i < 512; i++) {
            const int here = start[i];
            start[i] = sum;
            sum += here;
        }
        for (int i = 0; i < count; i++) swap[start[keys[i] >> shift & 511]++] = keys[i];
        memcpy(keys, swap, (size_t)count * sizeof *keys);
    }
    for (int i = 0; i < count; i++) weight[i] = keys[i] >> 9;
    weight[0] += weight[1];
    int root = 0, leaf = 2;
    for (int next = 1; next < count - 1; next++) {
        if (leaf >= count || weight[root] < weight[leaf]) {
            weight[next] = weight[root];
            weight[root++] = (uint32_t)next;
        } else {
            weight[next] = weight[leaf++];
        }
        if (leaf >= count || (root < next && weight[root] < weight[leaf])) {
            weight[next] += weight[root];
            weight[root++] = (uint32_t)next;
        } else {
            weight[next] += weight[leaf++];
        }
    }
    weight[count - 2] = 0;
    for (int next = count - 3; next >= 0; next--) weight[next] = weight[weight[next]] + 1;
    int available = 1, taken = 0, depth = 0, next = count - 1, internal = count - 2;
    while (available > 0) {
        while (internal >= 0 && (int)weight[internal] == depth) {
            taken++;
            internal--;
        }
        while (available > taken) {
            weight[next--] = (uint32_t)depth;
            available--;
        }
        available = 2 * taken;
        depth++;
        taken = 0;
    }
    int per_length[MAX_BITS + 2] = {0};
    for (int i = 0; i < count; i++) per_length[(int)weight[i] < limit ? weight[i] : (uint32_t)limit]++;
    uint32_t total = 0;
    for (int bits = 1; bits <= limit; bits++) total += (uint32_t)per_length[bits] << (limit - bits);
    for (; total > 1u << limit; total--) {
        per_length[limit]--;
        for (int bits = limit - 1; bits > 0; bits--) {
            if (per_length[bits]) {
                per_length[bits]--;
                per_length[bits + 1] += 2;
                break;
            }
        }
    }
    for (int bits = limit, at = 0; bits >= 1; bits--) {
        for (int i = 0; i < per_length[bits]; i++) lengths[keys[at++] & 511] = (unsigned char)bits;
    }
}

static void assign_codes(const unsigned char *lengths, int n, uint16_t *codes) {
    int count[MAX_BITS + 1] = {0}, next[MAX_BITS + 2] = {0};
    for (int i = 0; i < n; i++) count[lengths[i]]++;
    count[0] = 0;
    for (int bits = 1; bits <= MAX_BITS; bits++) next[bits] = (next[bits - 1] + count[bits - 1]) << 1;
    for (int i = 0; i < n; i++) {
        if (!lengths[i]) continue;
        const int code = next[lengths[i]]++;
        int reversed = 0;
        for (int bit = 0; bit < lengths[i]; bit++) reversed |= (code >> bit & 1) << (lengths[i] - 1 - bit);
        codes[i] = (uint16_t)reversed;
    }
}

/* The code lengths, run-length coded as RFC 1951 3.2.7 says, as symbols with their extra bits. */
static int run_lengths(const unsigned char *lengths, int n, unsigned char *symbols, unsigned char *extras) {
    int count = 0;
    for (int at = 0; at < n;) {
        const unsigned char value = lengths[at];
        int run = 1;
        while (at + run < n && lengths[at + run] == value) run++;
        at += run;
        if (value == 0) {
            while (run >= 11) {
                const int taken = run < 138 ? run : 138;
                symbols[count] = 18;
                extras[count++] = (unsigned char)(taken - 11);
                run -= taken;
            }
            if (run >= 3) {
                symbols[count] = 17;
                extras[count++] = (unsigned char)(run - 3);
                run = 0;
            }
        } else {
            symbols[count] = value;
            extras[count++] = 0;
            run--;
            while (run >= 3) {
                const int taken = run < 6 ? run : 6;
                symbols[count] = 16;
                extras[count++] = (unsigned char)(taken - 3);
                run -= taken;
            }
        }
        while (run-- > 0) {
            symbols[count] = value;
            extras[count++] = 0;
        }
    }
    return count;
}

static void put_stored(Deflate *d, const unsigned char *data, int size) {
    d->out[d->out_size++] = 0; /* not the last, stored, and the rest of the byte is padding */
    d->out[d->out_size++] = (unsigned char)size;
    d->out[d->out_size++] = (unsigned char)(size >> 8);
    d->out[d->out_size++] = (unsigned char)~size;
    d->out[d->out_size++] = (unsigned char)(~size >> 8);
    memcpy(d->out + d->out_size, data, (size_t)size);
    d->out_size += (size_t)size;
}

/* Bits go into a word that's written out whole, then moved on by however many bytes it filled: the same few instructions whatever the count. It can take 56 bits between `FLUSH`es. */
#define PUT(value, count)                       \
    do {                                        \
        held |= (uint64_t)(value) << held_bits; \
        held_bits += (count);                   \
    } while (0)
#define FLUSH()                                  \
    do {                                         \
        memcpy(out, &held, sizeof held);         \
        out += held_bits >> 3;                   \
        held >>= held_bits & ~7;                 \
        held_bits &= 7;                          \
    } while (0)

static void deflate_piece(Deflate *d, const unsigned char *data, int size) {
    const int bits = size <= 512 ? 9 : top_bit(size - 1) + 1 < HASH_BITS ? top_bit(size - 1) + 1 : HASH_BITS, shift = 32 - bits; /* no more slots than there are places to put in them, as they're all cleared */
    memset(d->head, 0, (size_t)2 << bits);
    memset(d->literal_freq, 0, sizeof d->literal_freq);
    memset(d->distance_freq, 0, sizeof d->distance_freq);
    d->token_count = 0;
    find_tokens(d, data, size, shift);

    unsigned char literal_lengths[LITERALS], distance_lengths[MAX_DISTANCES], code_length_lengths[CODE_SYMBOLS];
    uint16_t literal_codes[LITERALS], distance_codes[MAX_DISTANCES], code_length_codes[CODE_SYMBOLS];
    code_lengths(d->literal_freq, LITERALS, MAX_BITS, literal_lengths);
    code_lengths(d->distance_freq, MAX_DISTANCES, MAX_BITS, distance_lengths);
    int literal_count = LITERALS, distance_count = MAX_DISTANCES;
    while (literal_count > 257 && !literal_lengths[literal_count - 1]) literal_count--;
    while (distance_count > 1 && !distance_lengths[distance_count - 1]) distance_count--;

    unsigned char joined[LITERALS + MAX_DISTANCES], symbols[LITERALS + MAX_DISTANCES], extras[LITERALS + MAX_DISTANCES];
    memcpy(joined, literal_lengths, (size_t)literal_count);
    memcpy(joined + literal_count, distance_lengths, (size_t)distance_count);
    const int symbol_count = run_lengths(joined, literal_count + distance_count, symbols, extras);
    uint32_t code_freq[CODE_SYMBOLS] = {0};
    for (int i = 0; i < symbol_count; i++) code_freq[symbols[i]]++;
    code_lengths(code_freq, CODE_SYMBOLS, 7, code_length_lengths);
    int code_count = CODE_SYMBOLS;
    while (code_count > 4 && !code_length_lengths[order[code_count - 1]]) code_count--;

    /* In bits, to see whether it came to less than just storing it. */
    uint64_t cost = 3 + 5 + 5 + 4 + 3 * (uint64_t)code_count;
    for (int i = 0; i < symbol_count; i++) cost += code_length_lengths[symbols[i]] + (symbols[i] == 16 ? 2u : symbols[i] == 17 ? 3u : symbols[i] == 18 ? 7u : 0u);
    for (int i = 0; i < LITERALS; i++) cost += (uint64_t)d->literal_freq[i] * literal_lengths[i];
    for (int i = 0; i < 29; i++) cost += (uint64_t)d->literal_freq[257 + i] * (uint64_t)length_extra[i];
    for (int i = 0; i < MAX_DISTANCES; i++) cost += (uint64_t)d->distance_freq[i] * ((uint64_t)distance_lengths[i] + (uint64_t)distance_extra[i]);
    if ((cost + 42) / 8 >= (uint64_t)size + 5) {
        put_stored(d, data, size);
        return;
    }

    assign_codes(literal_lengths, literal_count, literal_codes);
    assign_codes(distance_lengths, distance_count, distance_codes);
    assign_codes(code_length_lengths, CODE_SYMBOLS, code_length_codes);
    uint64_t held = 0;
    int held_bits = 0;
    unsigned char *out = d->out + d->out_size;
    PUT(2 << 1, 3); /* not the last, dynamic */
    PUT(literal_count - 257, 5);
    PUT(distance_count - 1, 5);
    PUT(code_count - 4, 4);
    FLUSH();
    for (int i = 0; i < code_count; i++) {
        PUT(code_length_lengths[order[i]], 3);
        FLUSH();
    }
    for (int i = 0; i < symbol_count; i++) {
        PUT(code_length_codes[symbols[i]], code_length_lengths[symbols[i]]);
        if (symbols[i] >= 16) PUT(extras[i], symbols[i] == 16 ? 2 : symbols[i] == 17 ? 3 : 7);
        FLUSH();
    }
    const unsigned char *in = data;
    for (int t = 0; t <= d->token_count; t++) {
        const Token token = d->tokens[t];
        for (uint32_t left = token.literals; left > 0;) { /* three at a time between flushes, as each is at most 15 bits and the rest of a byte can be held over */
            const uint32_t now = left < 3 ? left : 3;
            for (uint32_t i = 0; i < now; i++) {
                PUT(literal_codes[in[i]], literal_lengths[in[i]]);
            }
            in += now;
            left -= now;
            FLUSH();
        }
        if (!token.length) break;
        const int length = LENGTH_SLOT[token.length], place = distance_code(token.distance);
        PUT(literal_codes[257 + length], literal_lengths[257 + length]);
        PUT(token.length - length_base[length], length_extra[length]);
        PUT(distance_codes[place], distance_lengths[place]);
        PUT(token.distance - distance_base[place], distance_extra[place]);
        FLUSH();
        in += token.length;
    }
    PUT(literal_codes[256], literal_lengths[256]);
    /* An empty stored block, which ends on a whole byte, so a client can use what it has so far. */
    PUT(0, 3);
    FLUSH();
    if (held_bits) {
        held_bits = 8;
        FLUSH();
    }
    memcpy(out, "\x00\x00\xFF\xFF", 4);
    d->out_size = (size_t)(out + 4 - d->out);
}

#undef PUT
#undef FLUSH

static const unsigned char GZIP_HEAD[10] = {0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 0xFF}; /* deflate, no flags, no time, an unknown system */

typedef struct DeflateJob {
    const SlString *data;
    unsigned char *out;
    size_t out_size;
} DeflateJob;

static void deflate_job(void *arg) {
    static _Thread_local Deflate *tables;
    if (!tables && !(tables = malloc(sizeof *tables))) abort();
    DeflateJob *job = arg;
    Deflate *d = tables;
    d->out = job->out;
    d->out_size = job->out_size;
    const size_t size = (size_t)job->data->len;
    for (size_t at = 0; at < size;) {
        const int piece = size - at < MAX_PIECE ? (int)(size - at) : MAX_PIECE;
        deflate_piece(d, (const unsigned char *)job->data->bytes + at, piece);
        at += (size_t)piece;
    }
    job->out_size = d->out_size;
}

SlString *sl_gzip_deflate(const SlString *data, bool first) {
    const size_t size = (size_t)data->len, pieces = size / MAX_PIECE + 1;
    unsigned char *out = malloc(size + pieces * 16 + sizeof GZIP_HEAD + 16); /* a word is written at a time, and it can go past where the bits stop */
    if (!out) abort();
    DeflateJob job = {data, out, 0};
    if (first) {
        memcpy(out, GZIP_HEAD, sizeof GZIP_HEAD);
        job.out_size = sizeof GZIP_HEAD;
    }
    if (size < BLOCKING_FROM) deflate_job(&job);
    else sl_blocking(deflate_job, &job);
    out[job.out_size] = 0;
    return sl_string_take((char *)out, (int64_t)job.out_size);
}

SlString *sl_gzip_end(int64_t crc, int64_t size, bool first) {
    const uint32_t c = (uint32_t)crc, n = (uint32_t)size;
    unsigned char out[sizeof GZIP_HEAD + 5 + 8];
    size_t at = 0;
    if (first) {
        memcpy(out, GZIP_HEAD, sizeof GZIP_HEAD);
        at = sizeof GZIP_HEAD;
    }
    memcpy(out + at, "\x01\x00\x00\xFF\xFF", 5); /* the last block, stored and empty */
    at += 5;
    for (int shift = 0; shift < 32; shift += 8) out[at++] = (unsigned char)(c >> shift);
    for (int shift = 0; shift < 32; shift += 8) out[at++] = (unsigned char)(n >> shift);
    return sl_string_copy((const char *)out, (int64_t)at);
}

int64_t sl_gzip_crc(int64_t so_far, const SlString *data) { return (int64_t)crc32_more((uint32_t)so_far, (const unsigned char *)data->bytes, (size_t)data->len); }
