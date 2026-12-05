/* What lib/sl_gzip.c writes, read back by zlib and by itself, and what it reads, against zlib's opinion, on damaged input: roundtrip [SECONDS]. Meant to be built with sanitizers. */
#define _GNU_SOURCE
#include <stdio.h>
#include <time.h>
#include <zlib.h>

#include "sl_gzip.h"

static uint64_t state = 20261109;
static uint64_t next(void) {
    state ^= state << 13;
    state ^= state >> 7;
    state ^= state << 17;
    return state;
}
static size_t below(size_t n) { return n ? next() % n : 0; }

static void fill(unsigned char *data, size_t size) {
    const int kind = (int)below(7);
    const size_t period = 1 + below(300);
    for (size_t i = 0; i < size; i++) {
        switch (kind) {
        case 0: data[i] = (unsigned char)next(); break;
        case 1: data[i] = 'a'; break;
        case 2: data[i] = (unsigned char)("abc"[below(3)]); break;
        case 3: data[i] = i >= period ? data[i - period] : (unsigned char)next(); break;
        case 4: data[i] = (unsigned char)("{\"id\":,name}0123456789"[below(22)]); break;
        case 5: data[i] = below(200) == 0 ? (unsigned char)next() : (i >= period ? data[i - period] : 'x'); break;
        default: data[i] = (unsigned char)(below(2) ? 0 : 255); break;
        }
    }
}

static size_t pick_size(void) {
    static const size_t edges[] = {0, 1, 2, 3, 4, 5, 7, 8, 9, 255, 256, 257, 258, 259, 260, 4095, 4096, 32767, 32768, 32769, 65534, 65535, 65536, 65537, 131070, 200000};
    return below(4) ? edges[below(sizeof edges / sizeof edges[0])] : below(70000);
}

static SlString *packed_of(const unsigned char *data, size_t size) {
    unsigned char *all = malloc(size * 2 + 65536);
    size_t written = 0, at = 0;
    int64_t crc = 0;
    bool first = true;
    while (at < size) {
        size_t piece = 1 + below(below(2) ? 100 : 80000);
        if (piece > size - at) piece = size - at;
        SlString in = {(int64_t)piece, (const char *)data + at};
        SlString *out = sl_gzip_deflate(&in, first);
        crc = sl_gzip_crc(crc, &in);
        first = false;
        memcpy(all + written, out->bytes, (size_t)out->len);
        written += (size_t)out->len;
        free((void *)out->bytes);
        free(out);
        at += piece;
    }
    SlString *end = sl_gzip_end(crc, (int64_t)size, first);
    memcpy(all + written, end->bytes, (size_t)end->len);
    written += (size_t)end->len;
    free((void *)end->bytes);
    free(end);
    return sl_string_take((char *)all, (int64_t)written);
}

static bool zlib_read(const unsigned char *in, size_t in_size, unsigned char *out, size_t room, size_t *got) {
    z_stream z = {0};
    inflateInit2(&z, 15 + 16);
    z.next_in = (Bytef *)in;
    z.avail_in = (uInt)in_size;
    z.next_out = out;
    z.avail_out = (uInt)room;
    const int result = inflate(&z, Z_FINISH);
    *got = room - z.avail_out;
    const bool finished = result == Z_STREAM_END && z.avail_in == 0;
    inflateEnd(&z);
    return finished;
}

int main(int argc, char **argv) {
    const time_t until = time(NULL) + (argc > 1 ? atoi(argv[1]) : 10);
    long cases = 0, damaged = 0, both_accept = 0, both_refuse = 0, only_ours = 0, only_zlib = 0;
    unsigned char *data = malloc(1 << 20), *back = malloc(1 << 20);
    while (time(NULL) < until) {
        const size_t size = pick_size();
        fill(data, size);
        SlString *packed = packed_of(data, size);
        size_t got = 0;
        if (!zlib_read((unsigned char *)packed->bytes, (size_t)packed->len, back, 1 << 20, &got) || got != size || memcmp(back, data, size) != 0) {
            printf("zlib can't read what was written, size %zu\n", size);
            return 1;
        }
        SlString *ours = sl_gzip_decompress(packed, (int64_t)size);
        if (!ours || (size_t)ours->len != size || memcmp(ours->bytes, data, size) != 0) {
            printf("it can't read what it wrote, size %zu: %s\n", size, ours ? "wrong" : "refused");
            return 1;
        }
        free((void *)ours->bytes);
        free(ours);
        if (size > 0) {
            SlString *small = sl_gzip_decompress(packed, (int64_t)size - 1);
            if (small || !sl_gzip_too_large()) {
                printf("a limit one short wasn't TooLarge, size %zu\n", size);
                return 1;
            }
        }
        for (int i = 0; i < 8; i++) {
            size_t damaged_size = (size_t)packed->len;
            unsigned char *copy = malloc(damaged_size + 1);
            memcpy(copy, packed->bytes, damaged_size);
            if (below(3) == 0) {
                damaged_size = below(damaged_size + 1);
            } else {
                for (int flips = 1 + (int)below(4); flips > 0; flips--) copy[below(damaged_size)] ^= (unsigned char)(1 << below(8));
            }
            SlString in = {(int64_t)damaged_size, (const char *)copy};
            SlString *read_back = sl_gzip_decompress(&in, 1 << 20);
            const bool theirs = zlib_read(copy, damaged_size, back, 1 << 20, &got);
            if (read_back && theirs) {
                both_accept++;
                if ((size_t)read_back->len != got || memcmp(read_back->bytes, back, got) != 0) {
                    printf("both accepted, and got different answers\n");
                    return 1;
                }
            } else if (read_back) {
                only_ours++;
            } else if (theirs) {
                only_zlib++;
            } else {
                both_refuse++;
            }
            if (read_back) {
                free((void *)read_back->bytes);
                free(read_back);
            }
            free(copy);
            damaged++;
        }
        free((void *)packed->bytes);
        free(packed);
        cases++;
    }
    printf("%ld round trips, %ld damaged: both accept %ld, both refuse %ld, only this one accepts %ld, only zlib accepts %ld\n", cases, damaged, both_accept, both_refuse, only_ours, only_zlib);
    return 0;
}
