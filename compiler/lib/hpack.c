#include <pthread.h>
#include <stdlib.h>
#include <string.h>

#include "hpack.h"

/* RFC 7541, appendix A. */
#define STATIC_COUNT 61
#define FIELD(name, value) {name, value, sizeof name - 1, sizeof value - 1}
static const struct {
    const char *name, *value;
    uint8_t name_len, value_len;
} STATIC_TABLE[STATIC_COUNT] = {
    FIELD(":authority", ""),
    FIELD(":method", "GET"),
    FIELD(":method", "POST"),
    FIELD(":path", "/"),
    FIELD(":path", "/index.html"),
    FIELD(":scheme", "http"),
    FIELD(":scheme", "https"),
    FIELD(":status", "200"),
    FIELD(":status", "204"),
    FIELD(":status", "206"),
    FIELD(":status", "304"),
    FIELD(":status", "400"),
    FIELD(":status", "404"),
    FIELD(":status", "500"),
    FIELD("accept-charset", ""),
    FIELD("accept-encoding", "gzip, deflate"),
    FIELD("accept-language", ""),
    FIELD("accept-ranges", ""),
    FIELD("accept", ""),
    FIELD("access-control-allow-origin", ""),
    FIELD("age", ""),
    FIELD("allow", ""),
    FIELD("authorization", ""),
    FIELD("cache-control", ""),
    FIELD("content-disposition", ""),
    FIELD("content-encoding", ""),
    FIELD("content-language", ""),
    FIELD("content-length", ""),
    FIELD("content-location", ""),
    FIELD("content-range", ""),
    FIELD("content-type", ""),
    FIELD("cookie", ""),
    FIELD("date", ""),
    FIELD("etag", ""),
    FIELD("expect", ""),
    FIELD("expires", ""),
    FIELD("from", ""),
    FIELD("host", ""),
    FIELD("if-match", ""),
    FIELD("if-modified-since", ""),
    FIELD("if-none-match", ""),
    FIELD("if-range", ""),
    FIELD("if-unmodified-since", ""),
    FIELD("last-modified", ""),
    FIELD("link", ""),
    FIELD("location", ""),
    FIELD("max-forwards", ""),
    FIELD("proxy-authenticate", ""),
    FIELD("proxy-authorization", ""),
    FIELD("range", ""),
    FIELD("referer", ""),
    FIELD("refresh", ""),
    FIELD("retry-after", ""),
    FIELD("server", ""),
    FIELD("set-cookie", ""),
    FIELD("strict-transport-security", ""),
    FIELD("transfer-encoding", ""),
    FIELD("user-agent", ""),
    FIELD("vary", ""),
    FIELD("via", ""),
    FIELD("www-authenticate", ""),
};

/*
 * RFC 7541, appendix B, as the number of bits in each byte's code, with the end-of-string symbol last. The code is canonical: codes of one length are in symbol order, and each
 * length starts where the one before left off. So the lengths are enough: the codes and the tree to decode them are worked out from these, once.
 */
#define SYMBOLS 257
#define END_OF_STRING 256
static const uint8_t HUFFMAN_BITS[SYMBOLS] = {
    13, 23, 28, 28, 28, 28, 28, 28, 28, 24, 30, 28, 28, 30, 28, 28, /* 0 */
    28, 28, 28, 28, 28, 28, 30, 28, 28, 28, 28, 28, 28, 28, 28, 28, /* 16 */
    6,  10, 10, 12, 13, 6,  8,  11, 10, 10, 8,  11, 8,  6,  6,  6, /* 32, from a space */
    5,  5,  5,  6,  6,  6,  6,  6,  6,  6,  7,  8,  15, 6,  12, 10, /* 48, from `0` */
    13, 6,  7,  7,  7,  7,  7,  7,  7,  7,  7,  7,  7,  7,  7,  7, /* 64, from `@` */
    7,  7,  7,  7,  7,  7,  7,  7,  8,  7,  8,  13, 19, 13, 14, 6, /* 80, from `P` */
    15, 5,  6,  5,  6,  5,  6,  6,  6,  5,  7,  7,  6,  6,  6,  5, /* 96, from a backtick */
    6,  7,  6,  5,  5,  6,  7,  7,  7,  7,  7,  15, 11, 14, 13, 28, /* 112, from `p` */
    20, 22, 20, 20, 22, 22, 22, 23, 22, 23, 23, 23, 23, 23, 24, 23, /* 128 */
    24, 24, 22, 23, 24, 23, 23, 23, 23, 21, 22, 23, 22, 23, 23, 24, /* 144 */
    22, 21, 20, 22, 22, 23, 23, 21, 23, 22, 22, 24, 21, 22, 23, 23, /* 160 */
    21, 21, 22, 21, 23, 22, 23, 23, 20, 22, 22, 22, 23, 22, 22, 23, /* 176 */
    26, 26, 20, 19, 22, 23, 22, 25, 26, 26, 26, 27, 27, 26, 24, 25, /* 192 */
    19, 21, 26, 27, 27, 26, 27, 24, 21, 21, 26, 26, 28, 27, 27, 27, /* 208 */
    20, 24, 20, 21, 22, 21, 21, 23, 22, 22, 25, 25, 24, 24, 26, 23, /* 224 */
    26, 27, 26, 26, 27, 27, 27, 27, 27, 28, 27, 27, 27, 27, 27, 26, /* 240 */
    30,
};
#define LONGEST_CODE 30

static uint32_t huffman_code[SYMBOLS];
/* A node is where to go for a 0 and for a 1: another node, or less than zero for a symbol, as -(symbol + 1). A complete code of 257 symbols has 256 of them. */
static int16_t huffman_tree[SYMBOLS - 1][2];
static bool huffman_built;

static bool huffman_complete(void) {
    uint64_t total = 0;
    for (int symbol = 0; symbol < SYMBOLS; symbol++) {
        if (HUFFMAN_BITS[symbol] < 5 || HUFFMAN_BITS[symbol] > LONGEST_CODE) return false;
        total += 1ull << (LONGEST_CODE - HUFFMAN_BITS[symbol]);
    }
    return total == 1ull << LONGEST_CODE;
}

static void huffman_build(void) {
    if (!huffman_complete()) return;
    uint32_t code = 0;
    int nodes = 1;
    for (int bits = 1; bits <= LONGEST_CODE; bits++) {
        code <<= 1;
        for (int symbol = 0; symbol < SYMBOLS; symbol++) {
            if (HUFFMAN_BITS[symbol] != bits) continue;
            huffman_code[symbol] = code;
            int at = 0;
            for (int bit = bits - 1; bit > 0; bit--) {
                int16_t *next = &huffman_tree[at][(code >> bit) & 1];
                if (*next == 0) {
                    if (nodes == SYMBOLS - 1) return;
                    *next = (int16_t)nodes++;
                }
                at = *next;
            }
            huffman_tree[at][code & 1] = (int16_t)-(symbol + 1);
            code++;
        }
    }
    huffman_built = true;
}

bool sl_hpack_huffman_ready(void) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, huffman_build);
    return huffman_built;
}

uint32_t sl_hpack_huffman_code(int symbol, int *bits) {
    *bits = HUFFMAN_BITS[symbol];
    return huffman_code[symbol];
}

size_t sl_hpack_huffman_length(const char *text, size_t len) {
    size_t bits = 0;
    for (size_t i = 0; i < len; i++) bits += HUFFMAN_BITS[(uint8_t)text[i]];
    return (bits + 7) / 8;
}

size_t sl_hpack_huffman_encode(uint8_t *out, const char *text, size_t len) {
    uint64_t held = 0;
    int have = 0;
    size_t n = 0;
    for (size_t i = 0; i < len; i++) {
        const uint8_t symbol = (uint8_t)text[i];
        held = held << HUFFMAN_BITS[symbol] | huffman_code[symbol];
        have += HUFFMAN_BITS[symbol];
        while (have >= 8) {
            have -= 8;
            out[n++] = (uint8_t)(held >> have);
        }
    }
    /* What's left of the last byte is the start of the end-of-string symbol, which is all ones. */
    if (have > 0) out[n++] = (uint8_t)(held << (8 - have) | (0xffu >> have));
    return n;
}

int64_t sl_hpack_huffman_decode(const uint8_t *from, size_t len, char *out) {
    if (!huffman_built) return -1;
    int at = 0, depth = 0;
    bool ones = true;
    int64_t n = 0;
    for (size_t i = 0; i < len; i++) {
        for (int bit = 7; bit >= 0; bit--) {
            const int one = (from[i] >> bit) & 1;
            const int next = huffman_tree[at][one];
            if (next < 0) {
                if (next == -(END_OF_STRING + 1)) return -1;
                out[n++] = (char)(-next - 1);
                at = depth = 0;
                ones = true;
            } else {
                at = next;
                depth++;
                ones = ones && one;
            }
        }
    }
    /* What's past the last symbol has to be padding, which is less than a byte of ones. Anything else is a way to write one string two ways. */
    return depth > 7 || !ones ? -1 : n;
}

static void table_init(HpackTable *t, size_t allowed) {
    memset(t, 0, sizeof *t);
    t->allowed = t->max_size = allowed;
    /* An entry counts for 32 bytes more than its text, so the table can never hold more than this many at once. */
    t->cap = (uint32_t)(allowed / 32 + 1);
    t->entries = calloc(t->cap, sizeof *t->entries);
    if (!t->entries) abort();
}

static void table_evict(HpackTable *t, size_t room) {
    while (t->count > 0 && t->size > room) {
        HpackEntry *oldest = &t->entries[t->first];
        t->size -= (size_t)oldest->name_len + oldest->value_len + 32;
        free(oldest->text);
        oldest->text = NULL;
        t->first = (t->first + 1) % t->cap;
        t->count--;
    }
}

static void table_free(HpackTable *t) {
    table_evict(t, 0);
    free(t->entries);
    t->entries = NULL;
}

/* Takes `text`. False if it's bigger than the whole table, which empties the table (RFC 7541 4.4), and then `text` is still the caller's. */
static bool table_add(HpackTable *t, char *text, size_t name_len, size_t value_len) {
    const size_t size = name_len + value_len + 32;
    if (size > t->max_size) {
        table_evict(t, 0);
        return false;
    }
    table_evict(t, t->max_size - size);
    t->entries[(t->first + t->count) % t->cap] = (HpackEntry){text, (uint32_t)name_len, (uint32_t)value_len};
    t->count++;
    t->size += size;
    return true;
}

/* From 1, which is the newest. */
static const HpackEntry *table_at(const HpackTable *t, uint32_t index) { return &t->entries[(t->first + t->count - index) % t->cap]; }

void sl_hpack_decoder_init(HpackDecoder *d, size_t table_size) {
    (void)sl_hpack_huffman_ready();
    memset(d, 0, sizeof *d);
    table_init(&d->table, table_size);
}

void sl_hpack_decoder_free(HpackDecoder *d) {
    table_free(&d->table);
    free(d->name);
    free(d->value);
    d->name = d->value = NULL;
}

/* A number that starts in the low `prefix` bits of a byte and continues seven bits at a time while the top bit is set. Nothing here needs one past 2^31. */
static bool read_number(const uint8_t **at, const uint8_t *end, int prefix, uint32_t *out) {
    if (*at >= end) return false;
    const uint32_t mask = (1u << prefix) - 1;
    uint64_t value = *(*at)++ & mask;
    if (value == mask) {
        for (int shift = 0;; shift += 7) {
            if (*at >= end || shift > 28) return false;
            const uint8_t byte = *(*at)++;
            value += (uint64_t)(byte & 0x7f) << shift;
            if (!(byte & 0x80)) break;
        }
    }
    if (value > 0x7fffffff) return false;
    *out = (uint32_t)value;
    return true;
}

/* A string, left in place in the block unless it's Huffman-coded, in which case it's decoded into `*scratch`. */
static const char *read_string(const uint8_t **at, const uint8_t *end, char **scratch, size_t *cap, const char **text, size_t *text_len) {
    if (*at >= end) return "a header block ends in the middle of a field";
    const bool coded = **at & 0x80;
    uint32_t len;
    if (!read_number(at, end, 7, &len) || len > (size_t)(end - *at)) return "a header block has a string that's longer than the block";
    const uint8_t *from = *at;
    *at += len;
    if (!coded) {
        *text = (const char *)from;
        *text_len = len;
        return NULL;
    }
    /* The shortest code is five bits. */
    const size_t need = (size_t)len * 8 / 5 + 1;
    if (need > *cap) {
        char *grown = realloc(*scratch, need);
        if (!grown) abort();
        *scratch = grown;
        *cap = need;
    }
    const int64_t decoded = sl_hpack_huffman_decode(from, len, *scratch);
    if (decoded < 0) return "a header block has a string that isn't Huffman-coded as it says";
    *text = *scratch;
    *text_len = (size_t)decoded;
    return NULL;
}

/* The name and value at an index: the static table, and then the dynamic one. */
static bool lookup(const HpackTable *t, uint32_t index, const char **name, size_t *name_len, const char **value, size_t *value_len) {
    if (index == 0) return false;
    if (index <= STATIC_COUNT) {
        *name = STATIC_TABLE[index - 1].name;
        *name_len = STATIC_TABLE[index - 1].name_len;
        *value = STATIC_TABLE[index - 1].value;
        *value_len = STATIC_TABLE[index - 1].value_len;
        return true;
    }
    if (index - STATIC_COUNT > t->count) return false;
    const HpackEntry *e = table_at(t, index - STATIC_COUNT);
    *name = e->text;
    *name_len = e->name_len;
    *value = e->text + e->name_len;
    *value_len = e->value_len;
    return true;
}

const char *sl_hpack_decode(HpackDecoder *d, const uint8_t *block, size_t len, HpackField field, void *arg) {
    /* A block of nothing can come as NULL, and NULL + 0 is undefined before C23, which clang 18's UBSan says. */
    const uint8_t *at = block, *end = len ? block + len : block;
    bool any = false;
    while (at < end) {
        const uint8_t first = *at;
        const char *name, *value;
        size_t name_len, value_len;
        uint32_t index;
        if (first & 0x80) {
            if (!read_number(&at, end, 7, &index) || !lookup(&d->table, index, &name, &name_len, &value, &value_len)) return "a header block points at a field that isn't in the table";
            field(arg, name, name_len, value, value_len);
            any = true;
            continue;
        }
        if ((first & 0xe0) == 0x20) {
            /* Only before any field, and only down from what SETTINGS allow, or a table could be made to grow without end. */
            if (any) return "a header block changes its table's size after a field";
            if (!read_number(&at, end, 5, &index) || index > d->table.allowed) return "a header block makes its table bigger than it's allowed";
            d->table.max_size = index;
            table_evict(&d->table, index);
            continue;
        }
        const bool remember = first & 0x40;
        if (!read_number(&at, end, remember ? 6 : 4, &index)) return "a header block ends in the middle of a field";
        const char *wrong;
        if (index == 0) {
            if ((wrong = read_string(&at, end, &d->name, &d->name_cap, &name, &name_len))) return wrong;
        } else if (!lookup(&d->table, index, &name, &name_len, &value, &value_len)) {
            return "a header block points at a name that isn't in the table";
        }
        if ((wrong = read_string(&at, end, &d->value, &d->value_cap, &value, &value_len))) return wrong;
        any = true;
        if (!remember) {
            field(arg, name, name_len, value, value_len);
            continue;
        }
        /* Copied before it goes in, as making room can take away the entry the name came from. */
        char *text = malloc(name_len + value_len + 1);
        if (!text) abort();
        memcpy(text, name, name_len);
        memcpy(text + name_len, value, value_len);
        const bool kept = table_add(&d->table, text, name_len, value_len);
        field(arg, text, name_len, text + name_len, value_len);
        if (!kept) free(text);
    }
    return NULL;
}

void sl_hpack_encoder_init(HpackEncoder *e, size_t table_size) {
    (void)sl_hpack_huffman_ready();
    memset(e, 0, sizeof *e);
    table_init(&e->table, table_size);
}

void sl_hpack_encoder_free(HpackEncoder *e) { table_free(&e->table); }

void sl_hpack_encoder_limit(HpackEncoder *e, size_t peer_allows) {
    const size_t size = peer_allows < e->table.allowed ? peer_allows : e->table.allowed;
    if (size == e->table.max_size) return;
    if (!e->resized || size < e->smallest) e->smallest = size;
    e->table.max_size = size;
    table_evict(&e->table, size);
    e->resized = true;
}

static size_t write_number(uint8_t *out, uint8_t pattern, int prefix, uint32_t value) {
    const uint32_t mask = (1u << prefix) - 1;
    if (value < mask) {
        out[0] = (uint8_t)(pattern | value);
        return 1;
    }
    out[0] = (uint8_t)(pattern | mask);
    value -= mask;
    size_t n = 1;
    while (value >= 0x80) {
        out[n++] = (uint8_t)(0x80 | (value & 0x7f));
        value >>= 7;
    }
    out[n++] = (uint8_t)value;
    return n;
}

/* Whichever way is shorter. */
static size_t write_string(uint8_t *out, const char *text, size_t len) {
    const size_t coded = sl_hpack_huffman_length(text, len);
    if (coded < len) {
        const size_t n = write_number(out, 0x80, 7, (uint32_t)coded);
        return n + sl_hpack_huffman_encode(out + n, text, len);
    }
    const size_t n = write_number(out, 0, 7, (uint32_t)len);
    memcpy(out + n, text, len);
    return n + len;
}

/* The index of this field, or of its name, in either table, or 0. `*whole` is whether the value's there too. */
static uint32_t find(const HpackTable *t, const char *name, size_t name_len, const char *value, size_t value_len, bool *whole) {
    uint32_t named = 0;
    *whole = false;
    for (uint32_t i = 0; i < STATIC_COUNT; i++) {
        if (STATIC_TABLE[i].name_len != name_len || memcmp(STATIC_TABLE[i].name, name, name_len) != 0) continue;
        if (STATIC_TABLE[i].value_len == value_len && memcmp(STATIC_TABLE[i].value, value, value_len) == 0) {
            *whole = true;
            return i + 1;
        }
        if (!named) named = i + 1;
    }
    for (uint32_t i = 1; i <= t->count; i++) {
        const HpackEntry *e = table_at(t, i);
        if (e->name_len != name_len || memcmp(e->text, name, name_len) != 0) continue;
        if (e->value_len == value_len && memcmp(e->text + name_len, value, value_len) == 0) {
            *whole = true;
            return STATIC_COUNT + i;
        }
        if (!named) named = STATIC_COUNT + i;
    }
    return named;
}

size_t sl_hpack_encode(HpackEncoder *e, uint8_t *out, const char *name, size_t name_len, const char *value, size_t value_len, HpackHow how) {
    size_t n = 0;
    if (e->resized) {
        if (e->smallest < e->table.max_size) n += write_number(out, 0x20, 5, (uint32_t)e->smallest);
        n += write_number(out + n, 0x20, 5, (uint32_t)e->table.max_size);
        e->resized = false;
    }
    bool whole;
    const uint32_t index = find(&e->table, name, name_len, value, value_len, &whole);
    if (whole) return n + write_number(out + n, 0x80, 7, index);
    /* Something that wouldn't fit would only empty the table for nothing. */
    const bool remember = how == HPACK_INDEXED && name_len + value_len + 32 <= e->table.max_size;
    n += remember ? write_number(out + n, 0x40, 6, index) : write_number(out + n, how == HPACK_NEVER ? 0x10 : 0, 4, index);
    if (!index) n += write_string(out + n, name, name_len);
    n += write_string(out + n, value, value_len);
    if (remember) {
        char *text = malloc(name_len + value_len + 1);
        if (!text) abort();
        memcpy(text, name, name_len);
        memcpy(text + name_len, value, value_len);
        if (!table_add(&e->table, text, name_len, value_len)) free(text);
    }
    return n;
}
