/*
 * HPACK, RFC 7541: how HTTP/2 writes header fields. The static table, a dynamic table, and Huffman coding both ways, for either end of a connection. It includes nothing from the
 * runtime and never parks, so it can be fuzzed alone. What it allocates is bounded by what it's told: a table's size and a block's length.
 */
#ifndef SLOPPY_HPACK_H
#define SLOPPY_HPACK_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/* A name and then its value, in one allocation. */
typedef struct HpackEntry {
    char *text;
    uint32_t name_len, value_len;
} HpackEntry;

/* A dynamic table: a ring with the newest last. `allowed` is the most SETTINGS allows, and `max_size` what it's been told to keep to, never more than that. */
typedef struct HpackTable {
    HpackEntry *entries;
    uint32_t cap, first, count;
    size_t size, max_size, allowed;
} HpackTable;

typedef struct HpackDecoder {
    HpackTable table;
    char *name, *value; /* a Huffman-coded string, decoded, kept while a field is being handed over */
    size_t name_cap, value_cap;
} HpackDecoder;

typedef struct HpackEncoder {
    HpackTable table;
    bool resized; /* the next block has to start by saying the table's new size */
    size_t smallest; /* and the least it's been since the last block, if that's less, as the other side has to forget what this one did */
} HpackEncoder;

/* How a field is written. What changes with every message isn't worth a place in the table, and a secret is marked so that nothing on the way puts it in one either. */
typedef enum HpackHow { HPACK_INDEXED, HPACK_PLAIN, HPACK_NEVER } HpackHow;

void sl_hpack_decoder_init(HpackDecoder *d, size_t table_size);
void sl_hpack_decoder_free(HpackDecoder *d);

/* Called with each field of a block, in order. What it's given is valid only until it returns. */
typedef void (*HpackField)(void *arg, const char *name, size_t name_len, const char *value, size_t value_len);

/* Decodes a whole header block. NULL, or what's wrong in words that quote nothing from the block; after that the table can't be trusted, so the connection is over.
 * It's up to `field` to stop keeping what's too much: this carries on, as the table has to see every field. */
const char *sl_hpack_decode(HpackDecoder *d, const uint8_t *block, size_t len, HpackField field, void *arg);

void sl_hpack_encoder_init(HpackEncoder *e, size_t table_size);
void sl_hpack_encoder_free(HpackEncoder *e);
/* What the other side's SETTINGS allow, which can only make the table smaller than it was made with. */
void sl_hpack_encoder_limit(HpackEncoder *e, size_t peer_allows);
/* The most one field can take, so there's room for it. */
static inline size_t hpack_room(size_t name_len, size_t value_len) { return name_len + value_len + 32; }
/* Writes one field at `out` and returns how many bytes that was. The name must already be lower case. */
size_t sl_hpack_encode(HpackEncoder *e, uint8_t *out, const char *name, size_t name_len, const char *value, size_t value_len, HpackHow how);

/* The parts, for tests. `sl_hpack_huffman_decode` gives the length, or -1 for what isn't a Huffman string, and needs room for `len * 8 / 5 + 1`. */
size_t sl_hpack_huffman_length(const char *text, size_t len);
size_t sl_hpack_huffman_encode(uint8_t *out, const char *text, size_t len);
int64_t sl_hpack_huffman_decode(const uint8_t *from, size_t len, char *out);
/* Builds the code from its lengths the first time, which each `init` above does and the other parts need. Whether the lengths come to exactly one, which they have to
 * for every string of bits to mean something. */
bool sl_hpack_huffman_ready(void);
/* The code for a byte, or for 256, which is the end of a string, and how many bits it has. */
uint32_t sl_hpack_huffman_code(int symbol, int *bits);

#endif
