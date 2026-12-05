/* Every compressor here, over the same file cut into the same pieces, each piece flushed so that whoever's reading can use it: compare FILE PIECE_BYTES [ROUNDS]. Prints one line per compressor. */
#define _GNU_SOURCE
#include <libdeflate.h>
#include <stdio.h>
#include <time.h>
#include <zlib-ng.h>
#include <zlib.h>

#include "sl_gzip.h"

static const unsigned char *input;
static size_t input_size, piece;
static unsigned char *output;
enum { OUTPUT_ROOM = 1 << 30 };

static double cpu_now(void) {
    struct timespec t;
    clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &t);
    return (double)t.tv_sec + (double)t.tv_nsec / 1e9;
}

static size_t sized(size_t at) { return input_size - at < piece ? input_size - at : piece; }

static size_t run_sloppy(int level) {
    (void)level;
    size_t total = 0;
    int64_t crc = 0;
    bool first = true;
    for (size_t at = 0; at < input_size; at += sized(at)) {
        SlString in = {(int64_t)sized(at), (const char *)input + at};
        SlString *out = sl_gzip_deflate(&in, first);
        crc = sl_gzip_crc(crc, &in);
        first = false;
        total += (size_t)out->len;
        free((void *)out->bytes);
        free(out);
    }
    SlString *end = sl_gzip_end(crc, (int64_t)input_size, first);
    total += (size_t)end->len;
    free((void *)end->bytes);
    free(end);
    return total;
}

/* The way nginx, Go and Node do it: one stream, whose window carries over between pieces, with a sync flush after each. */
static size_t run_zlib_stream(int level) {
    z_stream z = {0};
    deflateInit2(&z, level, Z_DEFLATED, 15 + 16, 8, Z_DEFAULT_STRATEGY);
    size_t total = 0;
    for (size_t at = 0; at < input_size; at += sized(at)) {
        z.next_in = (Bytef *)input + at;
        z.avail_in = (uInt)sized(at);
        z.next_out = output;
        z.avail_out = OUTPUT_ROOM;
        deflate(&z, Z_SYNC_FLUSH);
        total += OUTPUT_ROOM - z.avail_out;
    }
    z.next_out = output;
    z.avail_out = OUTPUT_ROOM;
    deflate(&z, Z_FINISH);
    total += OUTPUT_ROOM - z.avail_out;
    deflateEnd(&z);
    return total;
}

static size_t run_ng_stream(int level) {
    zng_stream z = {0};
    zng_deflateInit2(&z, level, Z_DEFLATED, 15 + 16, 8, Z_DEFAULT_STRATEGY);
    size_t total = 0;
    for (size_t at = 0; at < input_size; at += sized(at)) {
        z.next_in = input + at;
        z.avail_in = (uint32_t)sized(at);
        z.next_out = output;
        z.avail_out = OUTPUT_ROOM;
        zng_deflate(&z, Z_SYNC_FLUSH);
        total += OUTPUT_ROOM - z.avail_out;
    }
    z.next_out = output;
    z.avail_out = OUTPUT_ROOM;
    zng_deflate(&z, Z_FINISH);
    total += OUTPUT_ROOM - z.avail_out;
    zng_deflateEnd(&z);
    return total;
}

/* The shape Sloppy's has: each piece forgets the last. One state serves every piece, which is one state per thread and not per stream. */
static size_t run_zlib_reset(int level) {
    z_stream z = {0};
    deflateInit2(&z, level, Z_DEFLATED, -15, 8, Z_DEFAULT_STRATEGY);
    size_t total = 18;
    for (size_t at = 0; at < input_size; at += sized(at)) {
        z.next_in = (Bytef *)input + at;
        z.avail_in = (uInt)sized(at);
        z.next_out = output;
        z.avail_out = OUTPUT_ROOM;
        deflate(&z, Z_SYNC_FLUSH);
        total += OUTPUT_ROOM - z.avail_out;
        deflateReset(&z);
    }
    deflateEnd(&z);
    if (crc32(0, input, (uInt)input_size) == 1) total++;
    return total;
}

static size_t run_ng_reset(int level) {
    zng_stream z = {0};
    zng_deflateInit2(&z, level, Z_DEFLATED, -15, 8, Z_DEFAULT_STRATEGY);
    size_t total = 18;
    for (size_t at = 0; at < input_size; at += sized(at)) {
        z.next_in = input + at;
        z.avail_in = (uint32_t)sized(at);
        z.next_out = output;
        z.avail_out = OUTPUT_ROOM;
        zng_deflate(&z, Z_SYNC_FLUSH);
        total += OUTPUT_ROOM - z.avail_out;
        zng_deflateReset(&z);
    }
    zng_deflateEnd(&z);
    if (zng_crc32(0, input, (uint32_t)input_size) == 1) total++;
    return total;
}

/* What's best at this shape: libdeflate only compresses a whole buffer at once, so each piece is one, and five bytes each makes up for its not being able to end on a flush. */
static size_t run_libdeflate(int level) {
    struct libdeflate_compressor *c = libdeflate_alloc_compressor(level);
    size_t total = 18;
    for (size_t at = 0; at < input_size; at += sized(at)) total += libdeflate_deflate_compress(c, input + at, sized(at), output, OUTPUT_ROOM) + 5;
    libdeflate_free_compressor(c);
    if (libdeflate_crc32(0, input, input_size) == 1) total++;
    return total;
}

/* Reading: the same gzip file, made once by zlib at level 6. */
static unsigned char *packed;
static size_t packed_size;

static size_t read_sloppy(int level) {
    (void)level;
    SlString in = {(int64_t)packed_size, (const char *)packed};
    SlString *out = sl_gzip_decompress(&in, (int64_t)input_size);
    if (!out || (size_t)out->len != input_size) {
        printf("sloppy failed\n");
        exit(1);
    }
    size_t size = (size_t)out->len;
    free((void *)out->bytes);
    free(out);
    return size;
}

static size_t read_zlib(int level) {
    (void)level;
    z_stream z = {0};
    inflateInit2(&z, 15 + 16);
    z.next_in = packed;
    z.avail_in = (uInt)packed_size;
    z.next_out = output;
    z.avail_out = OUTPUT_ROOM;
    inflate(&z, Z_FINISH);
    size_t size = OUTPUT_ROOM - z.avail_out;
    inflateEnd(&z);
    return size;
}

static size_t read_ng(int level) {
    (void)level;
    zng_stream z = {0};
    zng_inflateInit2(&z, 15 + 16);
    z.next_in = packed;
    z.avail_in = (uint32_t)packed_size;
    z.next_out = output;
    z.avail_out = OUTPUT_ROOM;
    zng_inflate(&z, Z_FINISH);
    size_t size = OUTPUT_ROOM - z.avail_out;
    zng_inflateEnd(&z);
    return size;
}

static size_t read_libdeflate(int level) {
    (void)level;
    struct libdeflate_decompressor *c = libdeflate_alloc_decompressor();
    size_t size = 0;
    libdeflate_gzip_decompress(c, packed, packed_size, output, OUTPUT_ROOM, &size);
    libdeflate_free_decompressor(c);
    return size;
}

typedef struct Codec {
    const char *name;
    size_t (*run)(int);
    int level;
} Codec;

static const Codec codecs[] = {
    {"sloppy", run_sloppy, 0},
    {"libdeflate-1 pieces", run_libdeflate, 1},
    {"libdeflate-4 pieces", run_libdeflate, 4},
    {"libdeflate-6 pieces", run_libdeflate, 6},
    {"zlib-ng-1 pieces", run_ng_reset, 1},
    {"zlib-ng-6 pieces", run_ng_reset, 6},
    {"zlib-1 pieces", run_zlib_reset, 1},
    {"zlib-6 pieces", run_zlib_reset, 6},
    {"zlib-ng-1 window", run_ng_stream, 1},
    {"zlib-ng-6 window", run_ng_stream, 6},
    {"zlib-1 window", run_zlib_stream, 1},
    {"zlib-6 window", run_zlib_stream, 6},
};

int main(int argc, char **argv) {
    FILE *f = fopen(argv[1], "rb");
    if (!f) return 1;
    fseek(f, 0, SEEK_END);
    input_size = (size_t)ftell(f);
    fseek(f, 0, SEEK_SET);
    unsigned char *data = malloc(input_size);
    if (fread(data, 1, input_size, f) != input_size) return 1;
    fclose(f);
    input = data;
    piece = (size_t)atol(argv[2]);
    const int rounds = argc > 3 ? atoi(argv[3]) : 5;
    output = malloc(OUTPUT_ROOM);
    printf("%-22s %9s %8s %10s\n", "", "MB/s", "ratio", "bytes");
#ifdef ONLY_SLOPPY
    for (size_t i = 0; i < 1; i++) {
#else
    for (size_t i = 0; i < sizeof codecs / sizeof codecs[0]; i++) {
#endif
        double best = 1e18;
        size_t size = 0;
        for (int round = 0; round < rounds; round++) {
            const double started = cpu_now();
            size = codecs[i].run(codecs[i].level);
            const double took = cpu_now() - started;
            if (took < best) best = took;
        }
        printf("%-22s %9.1f %8.3f %10zu\n", codecs[i].name, (double)input_size / 1e6 / best, (double)input_size / (double)size, size);
    }
    z_stream z = {0};
    deflateInit2(&z, 6, Z_DEFLATED, 15 + 16, 8, Z_DEFAULT_STRATEGY);
    packed = malloc(input_size + input_size / 8 + 1024);
    z.next_in = (Bytef *)input;
    z.avail_in = (uInt)input_size;
    z.next_out = packed;
    z.avail_out = (uInt)(input_size + input_size / 8 + 1024);
    deflate(&z, Z_FINISH);
    packed_size = input_size + input_size / 8 + 1024 - z.avail_out;
    deflateEnd(&z);
    static const Codec readers[] = {{"read: sloppy", read_sloppy, 0}, {"read: libdeflate", read_libdeflate, 0}, {"read: zlib-ng", read_ng, 0}, {"read: zlib", read_zlib, 0}};
    for (size_t i = 0; i < sizeof readers / sizeof readers[0]; i++) {
        double best = 1e18;
        for (int round = 0; round < rounds; round++) {
            const double started = cpu_now();
            if (readers[i].run(0) != input_size) printf("%s came to the wrong size\n", readers[i].name);
            const double took = cpu_now() - started;
            if (took < best) best = took;
        }
        printf("%-22s %9.1f\n", readers[i].name, (double)input_size / 1e6 / best);
    }
    return 0;
}
