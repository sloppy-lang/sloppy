/* What LLVM and lld call of zlib, for the kit's llvm.so when LLVM is linked into it statically (kit/build.sh with KIT_LLVM), so the kit
   needs no zlib of the machine it runs on.

   - crc32, adler32 and adler32_combine, in full.
   - uncompress, in full: an inflater for zlib streams, which is how lld reads an input's zlib-compressed debug sections.
   - compress2 and compressBound write a valid zlib stream of stored blocks: what LLVM compresses with zlib comes out readable, only not
     smaller. Nothing a build does asks for it: it's for `--compress-debug-sections=zlib`, which no link recipe passes.
   - deflateInit2_ refuses, so lld's own `--compress-debug-sections=zlib`, which streams, stops with an error naming it. zstd, which lld
     also offers, is the vendored one in lib/zstd, in full.

   The inflater follows RFC 1950 and RFC 1951 as zlib's own example, puff.c, reads them: a bit at a time through canonical Huffman codes. */
#include <stddef.h>
#include <stdint.h>
#include <string.h>

enum { Z_OK = 0, Z_STREAM_ERROR = -2, Z_DATA_ERROR = -3, Z_BUF_ERROR = -5 };
enum { ADLER_BASE = 65521 };

unsigned long crc32(unsigned long crc, const unsigned char *buf, unsigned len) {
    static const uint32_t nibble[16] = {0x00000000, 0x1db71064, 0x3b6e20c8, 0x26d930ac, 0x76dc4190, 0x6b6b51f4, 0x4db26158, 0x5005713c,
                                        0xedb88320, 0xf00f9344, 0xd6d6a3e8, 0xcb61b38c, 0x9b64c2b0, 0x86d3d2d4, 0xa00ae278, 0xbdbdf21c};
    if (!buf) return 0;
    uint32_t c = ~(uint32_t)crc;
    for (unsigned i = 0; i < len; i++) {
        c ^= buf[i];
        c = (c >> 4) ^ nibble[c & 15];
        c = (c >> 4) ^ nibble[c & 15];
    }
    return ~c;
}

unsigned long adler32(unsigned long adler, const unsigned char *buf, unsigned len) {
    if (!buf) return 1;
    uint32_t a = adler & 0xffff, b = (adler >> 16) & 0xffff;
    while (len > 0) {
        unsigned n = len < 5552 ? len : 5552; /* the most bytes before b can overflow 32 bits */
        len -= n;
        while (n--) {
            a += *buf++;
            b += a;
        }
        a %= ADLER_BASE;
        b %= ADLER_BASE;
    }
    return a | (b << 16);
}

/* As zlib's: the Adler-32 of two pieces joined, from each one's and the second one's length. */
unsigned long adler32_combine(unsigned long adler1, unsigned long adler2, long len2) {
    if (len2 < 0) return 0xffffffffUL;
    unsigned rem = (unsigned)(len2 % ADLER_BASE);
    unsigned long sum1 = adler1 & 0xffff, sum2 = (rem * sum1) % ADLER_BASE;
    sum1 += (adler2 & 0xffff) + ADLER_BASE - 1;
    sum2 += ((adler1 >> 16) & 0xffff) + ((adler2 >> 16) & 0xffff) + ADLER_BASE - rem;
    if (sum1 >= ADLER_BASE) sum1 -= ADLER_BASE;
    if (sum1 >= ADLER_BASE) sum1 -= ADLER_BASE;
    if (sum2 >= 2UL * ADLER_BASE) sum2 -= 2UL * ADLER_BASE;
    if (sum2 >= ADLER_BASE) sum2 -= ADLER_BASE;
    return sum1 | (sum2 << 16);
}

/* Stored blocks of at most 65,535 bytes, each with 5 bytes before it, between a 2-byte header and the 4-byte Adler-32. */
unsigned long compressBound(unsigned long source_len) {
    return source_len + 5 * (source_len / 65535 + 1) + 6;
}

int compress2(unsigned char *dest, unsigned long *dest_len, const unsigned char *source, unsigned long source_len, int level) {
    (void)level;
    if (*dest_len < compressBound(source_len)) return Z_BUF_ERROR;
    unsigned char *at = dest;
    *at++ = 0x78; /* deflate, a 32 KB window */
    *at++ = 0x01; /* no dictionary, and the header a multiple of 31 */
    unsigned long left = source_len;
    const unsigned char *from = source;
    do {
        unsigned n = left < 65535 ? (unsigned)left : 65535;
        left -= n;
        *at++ = left == 0; /* BFINAL, and BTYPE 00: stored */
        *at++ = n & 0xff;
        *at++ = n >> 8;
        *at++ = ~n & 0xff;
        *at++ = (~n >> 8) & 0xff;
        memcpy(at, from, n);
        at += n;
        from += n;
    } while (left > 0);
    unsigned long sum = adler32(0, NULL, 0);
    for (unsigned long done = 0; done < source_len;) {
        unsigned n = source_len - done < 0x40000000 ? (unsigned)(source_len - done) : 0x40000000;
        sum = adler32(sum, source + done, n);
        done += n;
    }
    *at++ = sum >> 24;
    *at++ = sum >> 16;
    *at++ = sum >> 8;
    *at++ = sum;
    *dest_len = (unsigned long)(at - dest);
    return Z_OK;
}

typedef struct {
    const unsigned char *in;
    size_t in_len, in_at;
    uint32_t held;
    int held_count;
    unsigned char *out;
    size_t out_len, out_at;
    int error; /* Z_DATA_ERROR for input that ends early or is wrong, Z_BUF_ERROR for output that doesn't fit */
} Inflate;

typedef struct {
    short count[16];   /* how many codes of each length */
    short symbol[288]; /* the symbols, by code */
} Huffman;

static int bits(Inflate *s, int need) {
    uint32_t value = s->held;
    while (s->held_count < need) {
        if (s->in_at == s->in_len) {
            s->error = Z_DATA_ERROR;
            return 0;
        }
        value |= (uint32_t)s->in[s->in_at++] << s->held_count;
        s->held_count += 8;
    }
    s->held = value >> need;
    s->held_count -= need;
    return (int)(value & ((1u << need) - 1));
}

/* A canonical code from code lengths. Over-subscribed is wrong; incomplete is let through, and a code it lacks is wrong when it's read. */
static int build(Huffman *h, const short *lengths, int n) {
    short offsets[16];
    memset(h->count, 0, sizeof h->count);
    for (int i = 0; i < n; i++) h->count[lengths[i]]++;
    if (h->count[0] == n) return 0;
    int left = 1;
    for (int len = 1; len < 16; len++) {
        left <<= 1;
        left -= h->count[len];
        if (left < 0) return -1;
    }
    offsets[1] = 0;
    for (int len = 1; len < 15; len++) offsets[len + 1] = offsets[len] + h->count[len];
    for (int i = 0; i < n; i++)
        if (lengths[i] != 0) h->symbol[offsets[lengths[i]]++] = (short)i;
    return 0;
}

static int decode(Inflate *s, const Huffman *h) {
    int code = 0, first = 0, index = 0;
    for (int len = 1; len < 16; len++) {
        code |= bits(s, 1);
        if (s->error) return -1;
        int count = h->count[len];
        if (code - count < first) return h->symbol[index + (code - first)];
        index += count;
        first += count;
        first <<= 1;
        code <<= 1;
    }
    s->error = Z_DATA_ERROR;
    return -1;
}

static void codes(Inflate *s, const Huffman *lengths, const Huffman *distances) {
    static const short length_base[29] = {3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258};
    static const short length_extra[29] = {0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0};
    static const short distance_base[30] = {1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097,
                                            6145, 8193, 12289, 16385, 24577};
    static const short distance_extra[30] = {0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13};
    for (;;) {
        int symbol = decode(s, lengths);
        if (s->error) return;
        if (symbol < 256) {
            if (s->out_at == s->out_len) {
                s->error = Z_BUF_ERROR;
                return;
            }
            s->out[s->out_at++] = (unsigned char)symbol;
        } else if (symbol == 256) {
            return;
        } else {
            symbol -= 257;
            if (symbol >= 29) {
                s->error = Z_DATA_ERROR;
                return;
            }
            size_t len = (size_t)length_base[symbol] + (size_t)bits(s, length_extra[symbol]);
            int which = decode(s, distances);
            if (s->error) return;
            if (which >= 30) {
                s->error = Z_DATA_ERROR;
                return;
            }
            size_t distance = (size_t)distance_base[which] + (size_t)bits(s, distance_extra[which]);
            if (s->error) return;
            if (distance > s->out_at) {
                s->error = Z_DATA_ERROR;
                return;
            }
            if (len > s->out_len - s->out_at) {
                s->error = Z_BUF_ERROR;
                return;
            }
            for (; len > 0; len--, s->out_at++) s->out[s->out_at] = s->out[s->out_at - distance];
        }
    }
}

static void stored(Inflate *s) {
    s->held = 0;
    s->held_count = 0;
    if (s->in_len - s->in_at < 4) {
        s->error = Z_DATA_ERROR;
        return;
    }
    size_t len = s->in[s->in_at] | (size_t)s->in[s->in_at + 1] << 8;
    size_t check = s->in[s->in_at + 2] | (size_t)s->in[s->in_at + 3] << 8;
    s->in_at += 4;
    if (len != (~check & 0xffff) || len > s->in_len - s->in_at) {
        s->error = Z_DATA_ERROR;
        return;
    }
    if (len > s->out_len - s->out_at) {
        s->error = Z_BUF_ERROR;
        return;
    }
    memcpy(s->out + s->out_at, s->in + s->in_at, len);
    s->in_at += len;
    s->out_at += len;
}

static void fixed(Inflate *s) {
    Huffman lengths, distances;
    short l[288];
    int i = 0;
    for (; i < 144; i++) l[i] = 8;
    for (; i < 256; i++) l[i] = 9;
    for (; i < 280; i++) l[i] = 7;
    for (; i < 288; i++) l[i] = 8;
    build(&lengths, l, 288);
    for (i = 0; i < 30; i++) l[i] = 5;
    build(&distances, l, 30);
    codes(s, &lengths, &distances);
}

static void dynamic(Inflate *s) {
    static const short order[19] = {16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15};
    short l[320];
    Huffman lengths, distances;
    int nlen = bits(s, 5) + 257, ndist = bits(s, 5) + 1, ncode = bits(s, 4) + 4;
    if (s->error) return;
    if (nlen > 286 || ndist > 30) {
        s->error = Z_DATA_ERROR;
        return;
    }
    int i = 0;
    for (; i < ncode; i++) l[order[i]] = (short)bits(s, 3);
    for (; i < 19; i++) l[order[i]] = 0;
    if (s->error || build(&lengths, l, 19) != 0) {
        if (!s->error) s->error = Z_DATA_ERROR;
        return;
    }
    for (i = 0; i < nlen + ndist;) {
        int symbol = decode(s, &lengths);
        if (s->error) return;
        if (symbol < 16) {
            l[i++] = (short)symbol;
            continue;
        }
        short repeat = 0;
        int times;
        if (symbol == 16) {
            if (i == 0) {
                s->error = Z_DATA_ERROR;
                return;
            }
            repeat = l[i - 1];
            times = 3 + bits(s, 2);
        } else if (symbol == 17) {
            times = 3 + bits(s, 3);
        } else {
            times = 11 + bits(s, 7);
        }
        if (s->error) return;
        if (i + times > nlen + ndist) {
            s->error = Z_DATA_ERROR;
            return;
        }
        while (times--) l[i++] = repeat;
    }
    if (l[256] == 0 || build(&lengths, l, nlen) != 0 || build(&distances, l + nlen, ndist) != 0) {
        s->error = Z_DATA_ERROR;
        return;
    }
    codes(s, &lengths, &distances);
}

int uncompress(unsigned char *dest, unsigned long *dest_len, const unsigned char *source, unsigned long source_len) {
    if (source_len < 6) return Z_DATA_ERROR;
    unsigned cmf = source[0], flg = source[1];
    /* deflate with at most a 32 KB window, a header that's a multiple of 31, and no preset dictionary, which zlib's own uncompress refuses too */
    if ((cmf & 15) != 8 || (cmf >> 4) > 7 || (cmf * 256 + flg) % 31 != 0 || (flg & 0x20)) return Z_DATA_ERROR;
    Inflate s = {.in = source, .in_len = source_len, .in_at = 2, .out = dest, .out_len = *dest_len};
    int last;
    do {
        last = bits(&s, 1);
        int type = bits(&s, 2);
        if (s.error) break;
        if (type == 0) stored(&s);
        else if (type == 1) fixed(&s);
        else if (type == 2) dynamic(&s);
        else s.error = Z_DATA_ERROR;
    } while (!last && !s.error);
    *dest_len = s.out_at;
    if (s.error) return s.error;
    s.held = 0;
    s.held_count = 0;
    if (s.in_len - s.in_at < 4) return Z_DATA_ERROR;
    unsigned long sum = (unsigned long)s.in[s.in_at] << 24 | (unsigned long)s.in[s.in_at + 1] << 16 | (unsigned long)s.in[s.in_at + 2] << 8 | s.in[s.in_at + 3];
    unsigned long have = adler32(0, NULL, 0);
    for (size_t done = 0; done < s.out_at;) {
        unsigned n = s.out_at - done < 0x40000000 ? (unsigned)(s.out_at - done) : 0x40000000;
        have = adler32(have, dest + done, n);
        done += n;
    }
    return sum == have ? Z_OK : Z_DATA_ERROR;
}

/* lld compresses a section with zlib through these, in shards on threads. The kit refuses: see the top. */
int deflateInit2_(void *strm, int level, int method, int window_bits, int mem_level, int strategy, const char *version, int stream_size) {
    (void)strm, (void)level, (void)method, (void)window_bits, (void)mem_level, (void)strategy, (void)version, (void)stream_size;
    return Z_STREAM_ERROR;
}

int deflate(void *strm, int flush) {
    (void)strm, (void)flush;
    return Z_STREAM_ERROR;
}

int deflateEnd(void *strm) {
    (void)strm;
    return Z_STREAM_ERROR;
}
