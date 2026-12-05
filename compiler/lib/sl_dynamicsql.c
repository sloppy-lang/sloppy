/*
 * What `import std/dynamicsql` keeps in C on either engine: a batch of rows, which is one object however many rows it has.
 *
 * A batch is: the row and column counts as two `uint32_t`s, then each value's end as one `uint32_t` per value, with the top bit set for a NULL, then the values back to back.
 * So it costs 4 bytes a value plus their text, however many rows there are, and the last row's end gives the total length.
 */
#include <stdlib.h>
#include <string.h>
#include "sloppy.h"
#include "sl_dynamicsql.h"

#define BATCH_NULL 0x80000000u

static void *must(void *p) {
    if (!p) abort();
    return p;
}

void sl_dyn_rows_room(SlDynRows *b, int64_t more) {
    if (b->used + more <= b->room) return;
    b->room = (b->used + more) * 2 + 4096;
    b->values = must(realloc(b->values, (size_t)b->room));
}

void sl_dyn_rows_add(SlDynRows *b, const char *value, int64_t length) {
    if (b->cells >= b->ends_room) {
        b->ends_room = b->ends_room > 256 ? b->ends_room * 2 : 512;
        b->ends = must(realloc(b->ends, (size_t)b->ends_room * sizeof *b->ends));
    }
    if (!value) length = 0;
    sl_dyn_rows_room(b, length);
    if (length > 0) memcpy(b->values + b->used, value, (size_t)length);
    b->used += length;
    b->ends[b->cells++] = (uint32_t)b->used | (value ? 0 : BATCH_NULL);
}

SlString *sl_dyn_rows_take(SlDynRows *b) {
    const int64_t values = b->rows * b->width;
    const int64_t head = 8 + values * 4;
    const int64_t total = head + b->used;
    char *out = must(malloc((size_t)total + 1));
    const uint32_t counts[2] = {(uint32_t)b->rows, (uint32_t)b->width};
    memcpy(out, counts, sizeof counts);
    if (values > 0) memcpy(out + 8, b->ends, (size_t)values * 4);
    if (b->used > 0) memcpy(out + head, b->values, (size_t)b->used);
    out[total] = 0;
    b->rows = b->cells = b->used = 0;
    return sl_string_take(out, total);
}

void sl_dyn_rows_free(SlDynRows *b) {
    free(b->ends);
    free(b->values);
}

static uint32_t cell_end(const char *data, int64_t index) {
    uint32_t end;
    memcpy(&end, data + 8 + index * 4, 4);
    return end;
}

static int64_t batch_width(const char *data) {
    uint32_t width;
    memcpy(&width, data + 4, 4);
    return width;
}

SlString *sl_dyn_cell(const SlString *batch, int64_t row, int64_t column) {
    const char *data = batch->bytes;
    uint32_t rows;
    memcpy(&rows, data, 4);
    const int64_t width = batch_width(data), index = row * width + column;
    const uint32_t end = cell_end(data, index);
    if (end & BATCH_NULL) return NULL;
    const uint32_t start = index == 0 ? 0 : cell_end(data, index - 1) & ~BATCH_NULL;
    const char *values = data + 8 + (int64_t)rows * width * 4;
    return sl_string_copy_valid(values + start, (int64_t)(end - start));
}

bool sl_dyn_cell_is_null(const SlString *batch, int64_t row, int64_t column) {
    return (cell_end(batch->bytes, row * batch_width(batch->bytes) + column) & BATCH_NULL) != 0;
}
