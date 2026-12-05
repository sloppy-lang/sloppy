/*
 * Where tests/fetch/huffman.inc comes from, and a check that it's still what the nghttp2 on this machine says: HPACK's Huffman code for each byte, worked out from what
 * libnghttp2 writes through its public API, with nothing of lib/hpack.c in it. It isn't part of the suite, as that mustn't need nghttp2, and the file it made is.
 *
 *   cc tests/fetch/huffman_nghttp2.c -lnghttp2 -o build/scratch/huffman_nghttp2
 *   build/scratch/huffman_nghttp2                             prints the table, a `{code, bits},` to a line
 *   build/scratch/huffman_nghttp2 tests/fetch/huffman.inc     says whether that file is the same
 *
 * A byte's code is found by having nghttp2 write a header whose value is that byte and then forty of `0`, which is long enough that it chooses Huffman whatever the byte. The
 * code for `0` is five zero bits, so what's written is the byte's code, two hundred zero bits, and ones up to the end of the last byte, and the byte's code is what's left.
 */
#include <nghttp2/nghttp2.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define ZEROS 40

static int code_of(int byte, uint32_t *code, int *bits) {
    nghttp2_hd_deflater *deflater;
    if (nghttp2_hd_deflate_new(&deflater, 0) != 0) return 0;
    uint8_t value[1 + ZEROS];
    value[0] = (uint8_t)byte;
    memset(value + 1, '0', ZEROS);
    nghttp2_nv field = {(uint8_t *)"x", value, 1, sizeof value, NGHTTP2_NV_FLAG_NO_INDEX};
    uint8_t out[256];
    const ssize_t n = nghttp2_hd_deflate_hd(deflater, out, sizeof out, &field, 1);
    nghttp2_hd_deflate_del(deflater);
    if (n < 4) return 0;
    /* A literal with a new name: a byte that says so, the name as a length and that many bytes, and then the value the same way, with the top bit of its length for Huffman. */
    size_t at = 0;
    if (out[at] == 0x20) at++; /* a table of size 0 being said first */
    at++;
    at += 1 + (out[at] & 0x7f);
    if (!(out[at] & 0x80) || (out[at] & 0x7f) == 0x7f) return 0;
    const size_t len = out[at] & 0x7f;
    const uint8_t *coded = out + at + 1;
    if (at + 1 + len != (size_t)n) return 0;
    int padding = 0;
    while (padding < 8 && (coded[len - 1] >> padding & 1)) padding++;
    *bits = (int)len * 8 - padding - ZEROS * 5;
    if (*bits < 1 || *bits > 30) return 0;
    *code = 0;
    for (int i = 0; i < *bits; i++) *code = *code << 1 | (coded[i / 8] >> (7 - i % 8) & 1);
    for (int i = *bits; i < *bits + ZEROS * 5; i++) {
        if (coded[i / 8] >> (7 - i % 8) & 1) return 0;
    }
    return 1;
}

int main(int argc, char **argv) {
    char table[256 * 32] = "";
    size_t len = 0;
    for (int byte = 0; byte < 256; byte++) {
        uint32_t code;
        int bits;
        if (!code_of(byte, &code, &bits)) {
            fprintf(stderr, "nghttp2 didn't write byte %d in a way this can read\n", byte);
            return 1;
        }
        len += (size_t)snprintf(table + len, sizeof table - len, "{0x%x, %d},\n", code, bits);
    }
    if (argc < 2) {
        fputs(table, stdout);
        return 0;
    }
    FILE *file = fopen(argv[1], "r");
    if (!file) {
        perror(argv[1]);
        return 1;
    }
    /* Past whatever comment is at the top of it. */
    char committed[256 * 32 + 4096], *from;
    const size_t got = fread(committed, 1, sizeof committed - 1, file);
    fclose(file);
    committed[got] = 0;
    from = strstr(committed, "{0x");
    const int same = from && strcmp(from, table) == 0;
    printf("%s\n", same ? "all 256 codes are what nghttp2 writes" : "DIFFERENT from what nghttp2 writes");
    return !same;
}
