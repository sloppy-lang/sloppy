/*
 * HPACK and HTTP/2's frames on their own, under ASan and UBSan: first what RFC 7541 and RFC 9113 say they come to, and then mutated header blocks and frames, each in an allocation of
 * exactly its size, so that reading a byte past the end hits a redzone. A run of frames has to come to the same whichever way it's cut, since a socket can cut it anywhere, and
 * what's encoded has to decode to what it was.
 *
 *   h2 ROUNDS
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "h2.h"
#include "hpack.h"

static int failed, passed;

static void check(const char *what, bool good) {
    if (good) {
        passed++;
    } else {
        failed++;
        printf("FAILED h2: %s\n", what);
    }
}

static uint64_t state = 0x9e3779b97f4a7c15ull;
static uint64_t next(void) {
    state ^= state << 13;
    state ^= state >> 7;
    state ^= state << 17;
    return state;
}

static size_t unhex(const char *text, uint8_t *out) {
    size_t n = 0;
    for (const char *at = text; *at; at++) {
        if (*at == ' ') continue;
        unsigned byte;
        sscanf(at, "%2x", &byte);
        out[n++] = (uint8_t)byte;
        at++;
    }
    return n;
}

/* Fields as `name: value\n`, which is what the tests compare. */
typedef struct Seen {
    char text[8192];
    size_t len;
    uint64_t hash;
    int count;
} Seen;

static void see(void *arg, const char *name, size_t name_len, const char *value, size_t value_len) {
    Seen *s = arg;
    s->count++;
    for (size_t i = 0; i < name_len; i++) s->hash = (s->hash ^ (uint8_t)name[i]) * 0x100000001b3ull;
    s->hash = (s->hash ^ 0xff) * 0x100000001b3ull;
    for (size_t i = 0; i < value_len; i++) s->hash = (s->hash ^ (uint8_t)value[i]) * 0x100000001b3ull;
    s->hash = (s->hash ^ 0xfe) * 0x100000001b3ull;
    if (s->len + name_len + value_len + 4 > sizeof s->text) return;
    memcpy(s->text + s->len, name, name_len);
    s->len += name_len;
    memcpy(s->text + s->len, ": ", 2);
    s->len += 2;
    memcpy(s->text + s->len, value, value_len);
    s->len += value_len;
    s->text[s->len++] = '\n';
    s->text[s->len] = 0;
}

static void decodes_to(HpackDecoder *d, const char *what, const char *hex, const char *fields, size_t table_size) {
    uint8_t block[512];
    const size_t len = unhex(hex, block);
    uint8_t *exact = malloc(len);
    memcpy(exact, block, len);
    Seen seen = {0};
    const char *wrong = sl_hpack_decode(d, exact, len, see, &seen);
    free(exact);
    char said[256];
    snprintf(said, sizeof said, "%s decodes", what);
    check(said, !wrong && strcmp(seen.text, fields) == 0);
    if (wrong) printf("  %s\n", wrong);
    snprintf(said, sizeof said, "%s leaves a table of %zu bytes", what, table_size);
    check(said, d->table.size == table_size);
}

typedef struct Field {
    const char *name, *value;
} Field;

static void encodes_to(HpackEncoder *e, const char *what, const Field *fields, int count, const char *hex) {
    uint8_t want[512], got[512];
    const size_t want_len = unhex(hex, want);
    size_t n = 0;
    for (int i = 0; i < count; i++) n += sl_hpack_encode(e, got + n, fields[i].name, strlen(fields[i].name), fields[i].value, strlen(fields[i].value), HPACK_INDEXED);
    char said[256];
    snprintf(said, sizeof said, "%s encodes to what the RFC has", what);
    check(said, n == want_len && memcmp(got, want, n) == 0);
    if (n != want_len || memcmp(got, want, n) != 0) {
        for (size_t i = 0; i < n; i++) printf("%02x", got[i]);
        printf("\n");
    }
}

#define DATE1 "Mon, 21 Oct 2013 20:13:21 GMT"
#define DATE2 "Mon, 21 Oct 2013 20:13:22 GMT"
#define COOKIE "foo=ASDJKHQKBZXOQWEOPIUAXQWEOIU; max-age=3600; version=1"

/* Every byte's code as RFC 7541 has it, from somewhere other than lib/hpack.c, so that two lengths the wrong way round there can't agree with themselves and pass. */
static const struct {
    uint32_t code;
    int bits;
} HUFFMAN_EXPECTED[256] = {
#include "huffman.inc"
};

static void hpack_units(void) {
    check("the Huffman code's lengths come to exactly one", sl_hpack_huffman_ready());
    int different = 0, first = -1;
    for (int byte = 0; byte < 256; byte++) {
        int bits = 0;
        const uint32_t code = sl_hpack_huffman_code(byte, &bits);
        if (code == HUFFMAN_EXPECTED[byte].code && bits == HUFFMAN_EXPECTED[byte].bits) continue;
        if (first < 0) first = byte;
        different++;
    }
    check("each of the 256 bytes has the code RFC 7541 gives it", different == 0);
    if (different) printf("  %d are different, the first of them byte %d\n", different, first);
    int end_bits = 0;
    check("and the end of a string is thirty ones", sl_hpack_huffman_code(256, &end_bits) == 0x3fffffff && end_bits == 30);

    /* RFC 7541, C.4: requests, Huffman-coded, on one connection. */
    static const char *const REQUESTS[] = {
        "8286 8441 8cf1 e3c2 e5f2 3a6b a0ab 90f4 ff",
        "8286 84be 5886 a8eb 1064 9cbf",
        "8287 85bf 4088 25a8 49e9 5ba9 7d7f 8925 a849 e95b b8e8 b4bf",
    };
    static const Field ASKED[3][5] = {
        {{":method", "GET"}, {":scheme", "http"}, {":path", "/"}, {":authority", "www.example.com"}},
        {{":method", "GET"}, {":scheme", "http"}, {":path", "/"}, {":authority", "www.example.com"}, {"cache-control", "no-cache"}},
        {{":method", "GET"}, {":scheme", "https"}, {":path", "/index.html"}, {":authority", "www.example.com"}, {"custom-key", "custom-value"}},
    };
    static const int ASKED_COUNT[] = {4, 5, 5};
    static const size_t ASKED_TABLE[] = {57, 110, 164};
    HpackDecoder d;
    HpackEncoder e;
    sl_hpack_decoder_init(&d, 4096);
    sl_hpack_encoder_init(&e, 4096);
    for (int i = 0; i < 3; i++) {
        char want[1024] = "", what[64];
        for (int f = 0; f < ASKED_COUNT[i]; f++) snprintf(want + strlen(want), sizeof want - strlen(want), "%s: %s\n", ASKED[i][f].name, ASKED[i][f].value);
        snprintf(what, sizeof what, "RFC 7541 C.4.%d", i + 1);
        decodes_to(&d, what, REQUESTS[i], want, ASKED_TABLE[i]);
        encodes_to(&e, what, ASKED[i], ASKED_COUNT[i], REQUESTS[i]);
    }
    sl_hpack_decoder_free(&d);
    sl_hpack_encoder_free(&e);

    /* C.6: responses, with a table of 256 bytes, so that entries are pushed out. */
    static const char *const RESPONSES[] = {
        "4882 6402 5885 aec3 771a 4b61 96d0 7abe 9410 54d4 44a8 2005 9504 0b81 66e0 82a6 2d1b ff6e 919d 29ad 1718 63c7 8f0b 97c8 e9ae 82ae 43d3",
        "4883 640e ffc1 c0bf",
        "88c1 6196 d07a be94 1054 d444 a820 0595 040b 8166 e084 a62d 1bff c05a 839b d9ab 77ad 94e7 821d d7f2 e6c7 b335 dfdf cd5b 3960 d5af 2708 7f36 72c1 ab27 0fb5 291f 9587 3160 65c0 03ed 4ee5 b106 3d50 07",
    };
    static const Field ANSWERED[3][6] = {
        {{":status", "302"}, {"cache-control", "private"}, {"date", DATE1}, {"location", "https://www.example.com"}},
        {{":status", "307"}, {"cache-control", "private"}, {"date", DATE1}, {"location", "https://www.example.com"}},
        {{":status", "200"}, {"cache-control", "private"}, {"date", DATE2}, {"location", "https://www.example.com"}, {"content-encoding", "gzip"}, {"set-cookie", COOKIE}},
    };
    static const int ANSWERED_COUNT[] = {4, 4, 6};
    static const size_t ANSWERED_TABLE[] = {222, 222, 215};
    sl_hpack_decoder_init(&d, 256);
    sl_hpack_encoder_init(&e, 256);
    for (int i = 0; i < 3; i++) {
        char want[1024] = "", what[64];
        for (int f = 0; f < ANSWERED_COUNT[i]; f++) snprintf(want + strlen(want), sizeof want - strlen(want), "%s: %s\n", ANSWERED[i][f].name, ANSWERED[i][f].value);
        snprintf(what, sizeof what, "RFC 7541 C.6.%d", i + 1);
        decodes_to(&d, what, RESPONSES[i], want, ANSWERED_TABLE[i]);
        /* The RFC's own writes `307` with Huffman, which takes the three bytes it does without, and this writes whichever's shorter, or plain if neither is. */
        encodes_to(&e, what, ANSWERED[i], ANSWERED_COUNT[i], i == 1 ? "4803 3330 37c1 c0bf" : RESPONSES[i]);
    }
    sl_hpack_decoder_free(&d);
    sl_hpack_encoder_free(&e);

    /* C.2: literals without Huffman, in each of the three ways one can be written. */
    sl_hpack_decoder_init(&d, 4096);
    decodes_to(&d, "a literal that's remembered", "400a 6375 7374 6f6d 2d6b 6579 0d63 7573 746f 6d2d 6865 6164 6572", "custom-key: custom-header\n", 55);
    decodes_to(&d, "a literal that isn't", "040c 2f73 616d 706c 652f 7061 7468", ":path: /sample/path\n", 55);
    decodes_to(&d, "a literal that never is", "1008 7061 7373 776f 7264 0673 6563 7265 74", "password: secret\n", 55);
    decodes_to(&d, "a field by its index alone", "82", ":method: GET\n", 55);
    decodes_to(&d, "the newest entry is 62", "be", "custom-key: custom-header\n", 55);
    decodes_to(&d, "a table made smaller forgets", "20", "", 0);
    decodes_to(&d, "and can be made as big as it was allowed, with a number that takes three bytes", "3fe1 1f", "", 0);

    static const char *const BROKEN[] = {
        "80", /* index 0 */
        "bf", /* past the end of an empty table */
        "ff ff ff ff ff ff", /* a number that never ends */
        "ff ff ff ff ff 7f", /* or is too big */
        "3fe2 1f", /* a table of 4097, where 4096 is allowed */
        "8220", /* a new size after a field */
        "4005 6162", /* a name that says it's longer than the block */
        "40", /* nothing after the first byte */
        "4001 61", /* a name and no value */
        "0081 ff 00", /* a Huffman name that's all padding, and a byte of it at that */
        "0082 ffff 00", /* more than seven bits of padding */
        "0081 1e 00", /* padding that isn't ones: `a`, then 110 */
        "0084 ffff ffff 00", /* the end-of-string symbol itself */
        "7f", /* a name's index that carries on past the end */
    };
    for (size_t i = 0; i < sizeof BROKEN / sizeof *BROKEN; i++) {
        uint8_t block[64];
        const size_t len = unhex(BROKEN[i], block);
        uint8_t *exact = malloc(len);
        memcpy(exact, block, len);
        Seen seen = {0};
        char what[96];
        snprintf(what, sizeof what, "the block `%s` is refused", BROKEN[i]);
        check(what, sl_hpack_decode(&d, exact, len, see, &seen) != NULL);
        free(exact);
    }
    sl_hpack_decoder_free(&d);

    /* A field bigger than the table empties it, and is still handed over. */
    sl_hpack_decoder_init(&d, 64);
    decodes_to(&d, "a small entry", "4001 6101 62", "a: b\n", 34);
    uint8_t big[128] = {0x40, 0x01, 'k', 60};
    memset(big + 4, 'v', 60);
    Seen seen = {0};
    check("an entry bigger than its table decodes", sl_hpack_decode(&d, big, 64, see, &seen) == NULL && seen.len == 64);
    check("and leaves the table empty", d.table.size == 0 && d.table.count == 0);
    sl_hpack_decoder_free(&d);

    /* What the encoder is told not to remember, it doesn't, and says so in a way an intermediary has to keep to. */
    sl_hpack_encoder_init(&e, 4096);
    uint8_t out[128];
    size_t n = sl_hpack_encode(&e, out, "authorization", 13, "Bearer abc", 10, HPACK_NEVER);
    check("a secret is written as never to be indexed", n > 0 && out[0] == 0x1f && e.table.count == 0);
    n = sl_hpack_encode(&e, out, ":path", 5, "/one", 4, HPACK_PLAIN);
    check("what changes each time isn't remembered", n > 0 && out[0] == 0x04 && e.table.count == 0);
    n = sl_hpack_encode(&e, out, "x-kept", 6, "yes", 3, HPACK_INDEXED);
    check("what's worth remembering is", (out[0] & 0xc0) == 0x40 && e.table.count == 1);
    n = sl_hpack_encode(&e, out, "x-kept", 6, "yes", 3, HPACK_INDEXED);
    check("and is one byte the next time", n == 1 && out[0] == 0xbe);
    sl_hpack_encoder_limit(&e, 0);
    n = sl_hpack_encode(&e, out, "x-kept", 6, "yes", 3, HPACK_INDEXED);
    check("a table the other side won't keep is given up, and said to be", out[0] == 0x20 && (out[1] & 0xf0) == 0x00 && e.table.count == 0);
    sl_hpack_decoder_init(&d, 4096);
    seen = (Seen){0};
    check("which a decoder takes", sl_hpack_decode(&d, out, n, see, &seen) == NULL && strcmp(seen.text, "x-kept: yes\n") == 0 && d.table.max_size == 0);
    sl_hpack_decoder_free(&d);
    sl_hpack_encoder_free(&e);

    /* Every byte there is, through Huffman and back. */
    char all[256], back[256 * 8 / 5 + 8];
    uint8_t coded[1024];
    for (int i = 0; i < 256; i++) all[i] = (char)i;
    const size_t coded_len = sl_hpack_huffman_encode(coded, all, 256);
    check("every byte's code is as long as it says", coded_len == sl_hpack_huffman_length(all, 256));
    check("every byte comes back through Huffman", sl_hpack_huffman_decode(coded, coded_len, back) == 256 && memcmp(all, back, 256) == 0);
}

static size_t frame(uint8_t *out, uint32_t length, uint8_t type, uint8_t flags, uint32_t stream, const void *payload) {
    sl_h2_write_head(out, length, type, flags, stream);
    if (payload) memcpy(out + H2_FRAME_HEAD, payload, length);
    return H2_FRAME_HEAD + length;
}

static void frame_units(void) {
    uint8_t wire[64];
    H2Frame f;
    uint32_t code = 0;
    const char *why = NULL;
    size_t n = frame(wire, 8, H2_PING, H2_ACK, 0, "12345678");
    check("a frame's head comes back as it was written", sl_h2_next_frame(wire, n, 16384, &f, &code, &why) == 17 && f.length == 8 && f.type == H2_PING && f.flags == H2_ACK && f.stream == 0);
    for (size_t have = 0; have < n; have++) {
        if (sl_h2_next_frame(wire, have, 16384, &f, &code, &why) != 0) check("a frame that isn't all there yet waits", false);
    }
    wire[5] |= 0x80;
    check("the reserved bit of a stream's number is ignored", sl_h2_next_frame(wire, n, 16384, &f, &code, &why) == 17 && f.stream == 0);

    static const struct {
        const char *what;
        uint32_t length;
        uint8_t type, flags;
        uint32_t stream, code;
    } BAD[] = {
        {"a frame past the size allowed", 16385, H2_DATA, 0, 1, H2_FRAME_SIZE_ERROR},
        {"DATA on stream 0", 4, H2_DATA, 0, 0, H2_PROTOCOL_ERROR},
        {"HEADERS on stream 0", 4, H2_HEADERS, 0, 0, H2_PROTOCOL_ERROR},
        {"CONTINUATION on stream 0", 4, H2_CONTINUATION, 0, 0, H2_PROTOCOL_ERROR},
        {"a PRIORITY of four bytes", 4, H2_PRIORITY, 0, 1, H2_FRAME_SIZE_ERROR},
        {"PRIORITY on stream 0", 5, H2_PRIORITY, 0, 0, H2_PROTOCOL_ERROR},
        {"a RST_STREAM of five bytes", 5, H2_RST_STREAM, 0, 1, H2_FRAME_SIZE_ERROR},
        {"RST_STREAM on stream 0", 4, H2_RST_STREAM, 0, 0, H2_PROTOCOL_ERROR},
        {"SETTINGS on a stream", 6, H2_SETTINGS, 0, 1, H2_PROTOCOL_ERROR},
        {"a SETTINGS of five bytes", 5, H2_SETTINGS, 0, 0, H2_FRAME_SIZE_ERROR},
        {"an acknowledgement of SETTINGS with something in it", 6, H2_SETTINGS, H2_ACK, 0, H2_FRAME_SIZE_ERROR},
        {"a PING of seven bytes", 7, H2_PING, 0, 0, H2_FRAME_SIZE_ERROR},
        {"PING on a stream", 8, H2_PING, 0, 1, H2_PROTOCOL_ERROR},
        {"a GOAWAY of seven bytes", 7, H2_GOAWAY, 0, 0, H2_FRAME_SIZE_ERROR},
        {"GOAWAY on a stream", 8, H2_GOAWAY, 0, 3, H2_PROTOCOL_ERROR},
        {"a WINDOW_UPDATE of three bytes", 3, H2_WINDOW_UPDATE, 0, 0, H2_FRAME_SIZE_ERROR},
    };
    for (size_t i = 0; i < sizeof BAD / sizeof *BAD; i++) {
        uint8_t head[H2_FRAME_HEAD];
        sl_h2_write_head(head, BAD[i].length, BAD[i].type, BAD[i].flags, BAD[i].stream);
        code = 99;
        char what[96];
        snprintf(what, sizeof what, "%s is refused from its head alone, as %s", BAD[i].what, sl_h2_error_name(BAD[i].code));
        check(what, sl_h2_next_frame(head, sizeof head, 16384, &f, &code, &why) == -1 && code == BAD[i].code);
    }
    uint8_t unknown[H2_FRAME_HEAD];
    sl_h2_write_head(unknown, 0, 0x42, 0xff, 7);
    check("a kind of frame nobody knows is one to skip", sl_h2_next_frame(unknown, sizeof unknown, 16384, &f, &code, &why) == 9);

    const uint8_t *content;
    size_t content_len;
    uint8_t padded[] = {3, 'h', 'i', 0, 0, 0};
    f = (H2Frame){sizeof padded, H2_DATA, H2_PADDED, 1};
    check("padding is taken off", sl_h2_frame_content(&f, padded, &content, &content_len, &why) && content_len == 2 && memcmp(content, "hi", 2) == 0);
    padded[0] = 5;
    check("padding that's all of the frame leaves nothing", sl_h2_frame_content(&f, padded, &content, &content_len, &why) && content_len == 0);
    padded[0] = 6;
    check("padding longer than the frame is refused", !sl_h2_frame_content(&f, padded, &content, &content_len, &why));
    f = (H2Frame){0, H2_DATA, H2_PADDED, 1};
    check("a padded frame with nothing in it is refused", !sl_h2_frame_content(&f, padded, &content, &content_len, &why));
    uint8_t weighted[] = {1, 0, 0, 0, 0, 16, 0x82, 0};
    f = (H2Frame){sizeof weighted, H2_HEADERS, H2_PADDED | H2_HAS_PRIORITY, 1};
    check("a priority in HEADERS is skipped", sl_h2_frame_content(&f, weighted, &content, &content_len, &why) && content_len == 1 && content[0] == 0x82);
    f = (H2Frame){4, H2_HEADERS, H2_HAS_PRIORITY, 1};
    check("HEADERS too short for its priority is refused", !sl_h2_frame_content(&f, weighted, &content, &content_len, &why));

    H2Settings s;
    sl_h2_settings_default(&s);
    uint8_t settings[36];
    n = sl_h2_write_setting(settings, H2_SET_MAX_STREAMS, 7);
    n += sl_h2_write_setting(settings + n, H2_SET_WINDOW, 1 << 20);
    n += sl_h2_write_setting(settings + n, 0x99, 5);
    n += sl_h2_write_setting(settings + n, H2_SET_FRAME_SIZE, 32768);
    check("SETTINGS are read, with one nobody knows skipped", sl_h2_read_settings(settings, n, &s, &why) == 0 && s.max_streams == 7 && s.window == 1 << 20 && s.frame_size == 32768 && s.table_size == 4096);
    sl_h2_write_setting(settings, H2_SET_WINDOW, 0x80000000u);
    check("a window past 2^31-1 is a flow control error", sl_h2_read_settings(settings, 6, &s, &why) == H2_FLOW_CONTROL_ERROR);
    sl_h2_write_setting(settings, H2_SET_FRAME_SIZE, 16383);
    check("a frame size under 16384 is refused", sl_h2_read_settings(settings, 6, &s, &why) == H2_PROTOCOL_ERROR);
    sl_h2_write_setting(settings, H2_SET_FRAME_SIZE, 1 << 24);
    check("a frame size past 2^24-1 is refused", sl_h2_read_settings(settings, 6, &s, &why) == H2_PROTOCOL_ERROR);
    sl_h2_write_setting(settings, H2_SET_ENABLE_PUSH, 2);
    check("ENABLE_PUSH of 2 is refused", sl_h2_read_settings(settings, 6, &s, &why) == H2_PROTOCOL_ERROR);

    H2Block block = {0};
    H2Frame headers = {2, H2_HEADERS, 0, 5}, more = {2, H2_CONTINUATION, 0, 5}, last = {1, H2_CONTINUATION, H2_END_HEADERS, 5};
    H2Frame other = {2, H2_CONTINUATION, 0, 7}, data = {2, H2_DATA, 0, 5};
    check("a CONTINUATION with no block open isn't allowed", !sl_h2_block_allows(&block, &more));
    check("a block in pieces", sl_h2_block_add(&block, &headers, (const uint8_t *)"ab", 2, 16) == H2_BLOCK_MORE);
    check("nothing but its CONTINUATION can come next", sl_h2_block_allows(&block, &more) && !sl_h2_block_allows(&block, &other) && !sl_h2_block_allows(&block, &data) && !sl_h2_block_allows(&block, &headers));
    check("and more", sl_h2_block_add(&block, &more, (const uint8_t *)"cd", 2, 16) == H2_BLOCK_MORE);
    check("and its end", sl_h2_block_add(&block, &last, (const uint8_t *)"e", 1, 16) == H2_BLOCK_DONE && block.len == 5 && memcmp(block.bytes, "abcde", 5) == 0);
    sl_h2_block_reset(&block);
    check("a block past its limit by a byte", sl_h2_block_add(&block, &headers, (const uint8_t *)"ab", 2, 3) == H2_BLOCK_MORE && sl_h2_block_add(&block, &more, (const uint8_t *)"cd", 2, 3) == H2_BLOCK_TOO_LONG);
    sl_h2_block_reset(&block);
    check("a block of exactly its limit", sl_h2_block_add(&block, &headers, (const uint8_t *)"ab", 2, 3) == H2_BLOCK_MORE && sl_h2_block_add(&block, &last, (const uint8_t *)"c", 1, 3) == H2_BLOCK_DONE);
    sl_h2_block_reset(&block);
    H2Frame empty = {0, H2_CONTINUATION, 0, 5};
    H2BlockStep step = sl_h2_block_add(&block, &headers, (const uint8_t *)"ab", 2, 1 << 20);
    int taken = 0;
    while (step == H2_BLOCK_MORE && taken < 1000) {
        step = sl_h2_block_add(&block, &empty, NULL, 0, 1 << 20);
        taken++;
    }
    check("CONTINUATION frames with nothing in them are only taken a few times", step == H2_BLOCK_TOO_LONG && taken < 16);
    sl_h2_block_free(&block);

    static const struct {
        const char *name, *value;
        bool good;
    } FIELDS[] = {
        {"content-type", "text/plain", true},
        {":status", "200", true},
        {"x", "", true},
        {"x", "a b\tc", true},
        {"x", "caf\xc3\xa9", true},
        {"Content-Type", "text/plain", false},
        {"", "x", false},
        {":", "x", false},
        {"a b", "x", false},
        {"a:b", "x", false},
        {"x", "a\rb", false},
        {"x", "a\nb", false},
        {"x", " a", false},
        {"x", "a ", false},
        {"x", "a\t", false},
        {"x", "a\x01", false},
        {"x", "a\x7f", false},
        {"connection", "close", false},
        {"keep-alive", "1", false},
        {"proxy-connection", "x", false},
        {"transfer-encoding", "chunked", false},
        {"upgrade", "h2c", false},
        {"te", "gzip", false},
        {"te", "trailers", true},
    };
    for (size_t i = 0; i < sizeof FIELDS / sizeof *FIELDS; i++) {
        char what[96];
        snprintf(what, sizeof what, "the field `%s` with a value of %zu bytes is %s", FIELDS[i].name, strlen(FIELDS[i].value), FIELDS[i].good ? "taken" : "refused");
        check(what, !sl_h2_check_field(FIELDS[i].name, strlen(FIELDS[i].name), FIELDS[i].value, strlen(FIELDS[i].value)) == FIELDS[i].good);
    }
    check("a NUL in a value is refused", sl_h2_check_field("x", 1, "a\0b", 3) != NULL);
    check("every code has a name", strcmp(sl_h2_error_name(H2_REFUSED_STREAM), "REFUSED_STREAM") == 0 && strcmp(sl_h2_error_name(H2_HTTP_1_1_REQUIRED), "HTTP_1_1_REQUIRED") == 0 && sl_h2_error_name(999) != NULL);
}

static uint8_t *exactly(const uint8_t *from, size_t len) {
    uint8_t *exact = malloc(len ? len : 1);
    memcpy(exact, from, len);
    return exact;
}

static size_t mutate(uint8_t *text, size_t len, size_t room) {
    const int changes = (int)(next() % 6);
    for (int i = 0; i < changes && len > 0; i++) {
        const size_t at = next() % len;
        switch (next() % 5) {
        case 0: text[at] = (uint8_t)next(); break;
        case 1: text[at] ^= (uint8_t)(1u << (next() % 8)); break;
        case 2:
            memmove(text + at, text + at + 1, len - at - 1);
            len--;
            break;
        case 3:
            if (len < room) {
                memmove(text + at + 1, text + at, len - at);
                text[at] = (uint8_t)next();
                len++;
            }
            break;
        case 4: text[at] = (uint8_t)"\x00\x7f\x80\xff\x3f\x1f\x0f"[next() % 7]; break;
        }
    }
    return len;
}

/* A header list of anything at all, written and read back, with the tables on both sides going through whatever that does to them. */
static void fuzz_round_trip(HpackEncoder *e, HpackDecoder *d) {
    static const char *const NAMES[] = {":status", "content-type", "x-a", "set-cookie", "x-long-name-that-goes-on", "date", "a"};
    uint8_t out[4096];
    char want[4096] = "";
    size_t n = 0, want_len = 0;
    if (next() % 50 == 0) sl_hpack_encoder_limit(e, next() % 5000);
    const int count = (int)(next() % 8);
    for (int i = 0; i < count; i++) {
        const char *name = NAMES[next() % (sizeof NAMES / sizeof *NAMES)];
        char value[200];
        const size_t value_len = next() % 3 == 0 ? next() % sizeof value : next() % 12;
        for (size_t v = 0; v < value_len; v++) value[v] = next() % 4 == 0 ? (char)next() : (char)('a' + next() % 6);
        n += sl_hpack_encode(e, out + n, name, strlen(name), value, value_len, (HpackHow)(next() % 3));
        memcpy(want + want_len, name, strlen(name));
        want_len += strlen(name);
        memcpy(want + want_len, ": ", 2);
        want_len += 2;
        memcpy(want + want_len, value, value_len);
        want_len += value_len;
        want[want_len++] = '\n';
    }
    uint8_t *exact = exactly(out, n);
    Seen seen = {0};
    const char *wrong = sl_hpack_decode(d, exact, n, see, &seen);
    free(exact);
    if (wrong || seen.len != want_len || memcmp(seen.text, want, want_len) != 0) {
        fprintf(stderr, "FAILED h2 fuzz: what was encoded didn't decode to what it was: %s\n", wrong ? wrong : "it's different");
        exit(1);
    }
    /* A new size is only said with the next field, so until then one side has forgotten what the other hasn't yet. */
    if (!e->resized && (e->table.size != d->table.size || e->table.count != d->table.count)) {
        fprintf(stderr, "FAILED h2 fuzz: the two ends' tables came apart\n");
        exit(1);
    }
}

static void fuzz_block(void) {
    static const char *const SEEDS[] = {
        "8286 8441 8cf1 e3c2 e5f2 3a6b a0ab 90f4 ff",
        "4882 6402 5885 aec3 771a 4b61 96d0 7abe 9410 54d4 44a8 2005 9504 0b81 66e0 82a6 2d1b ff6e 919d 29ad 1718 63c7 8f0b 97c8 e9ae 82ae 43d3",
        "400a 6375 7374 6f6d 2d6b 6579 0d63 7573 746f 6d2d 6865 6164 6572 be be 3fe1 1f",
        "20 88 4001 6101 62 be bf 1008 7061 7373 776f 7264 0673 6563 7265 74",
    };
    uint8_t text[256];
    size_t len = unhex(SEEDS[next() % (sizeof SEEDS / sizeof *SEEDS)], text);
    len = mutate(text, len, sizeof text);
    uint8_t *exact = exactly(text, len);
    HpackDecoder d;
    sl_hpack_decoder_init(&d, next() % 2 ? 4096 : 64);
    Seen seen = {0};
    /* Twice, as the second time has whatever the first left in the table. */
    (void)sl_hpack_decode(&d, exact, len, see, &seen);
    (void)sl_hpack_decode(&d, exact, len, see, &seen);
    if (d.table.size > d.table.max_size || d.table.max_size > d.table.allowed) {
        fprintf(stderr, "FAILED h2 fuzz: a table got past its limit\n");
        exit(1);
    }
    sl_hpack_decoder_free(&d);
    free(exact);

    /* Any bytes at all as a Huffman string. */
    char out[256 * 8 / 5 + 8];
    exact = exactly(text, len);
    const int64_t decoded = sl_hpack_huffman_decode(exact, len, out);
    if (decoded > (int64_t)(len * 8 / 5 + 1)) {
        fprintf(stderr, "FAILED h2 fuzz: a Huffman string came to more than its bits could\n");
        exit(1);
    }
    /* What decodes has only one way of being written. */
    if (decoded >= 0) {
        uint8_t again[256 + 8];
        if (sl_hpack_huffman_encode(again, out, (size_t)decoded) != len || memcmp(again, exact, len) != 0) {
            fprintf(stderr, "FAILED h2 fuzz: a Huffman string decoded, and isn't what encoding that gives\n");
            exit(1);
        }
    }
    free(exact);
}

/* What a connection's reader does with what arrives, as far as these files go, with everything it finds folded into one number. */
typedef struct Walk {
    uint8_t held[1 << 16];
    size_t len;
    H2Block block;
    HpackDecoder decoder;
    H2Settings settings;
    Seen seen;
    bool over;
} Walk;

static void walk_start(Walk *w) {
    w->len = 0;
    w->over = false;
    w->block = (H2Block){0};
    w->seen = (Seen){0};
    sl_hpack_decoder_init(&w->decoder, 4096);
    sl_h2_settings_default(&w->settings);
}

static void walk_end(Walk *w) {
    sl_h2_block_free(&w->block);
    sl_hpack_decoder_free(&w->decoder);
}

static void fold(Walk *w, uint64_t value) { w->seen.hash = (w->seen.hash ^ value) * 0x100000001b3ull; }

static void walk_stop(Walk *w, uint64_t why) {
    fold(w, 0xdead0000 + why);
    w->over = true;
}

static void walk_feed(Walk *w, const uint8_t *piece, size_t len) {
    if (w->over) return;
    if (len > sizeof w->held - w->len) abort();
    memcpy(w->held + w->len, piece, len);
    w->len += len;
    size_t at = 0;
    while (!w->over) {
        H2Frame f;
        uint32_t code = 0;
        const char *why = NULL;
        /* In an allocation of what's there and no more. */
        uint8_t *exact = exactly(w->held + at, w->len - at);
        const int64_t size = sl_h2_next_frame(exact, w->len - at, 1024, &f, &code, &why);
        if (size == 0) {
            free(exact);
            break;
        }
        if (size < 0) {
            free(exact);
            walk_stop(w, code);
            break;
        }
        const uint8_t *payload = exact + H2_FRAME_HEAD, *content = payload;
        size_t content_len = f.length;
        fold(w, (uint64_t)f.type << 40 | (uint64_t)f.flags << 32 | f.stream);
        if (!sl_h2_block_allows(&w->block, &f)) {
            walk_stop(w, 100);
        } else if ((f.type == H2_DATA || f.type == H2_HEADERS) && !sl_h2_frame_content(&f, payload, &content, &content_len, &why)) {
            walk_stop(w, 101);
        } else if (f.type == H2_HEADERS || f.type == H2_CONTINUATION) {
            const H2BlockStep step = sl_h2_block_add(&w->block, &f, content, content_len, 512);
            if (step == H2_BLOCK_TOO_LONG) {
                walk_stop(w, 102);
            } else if (step == H2_BLOCK_DONE) {
                if (sl_hpack_decode(&w->decoder, w->block.bytes, w->block.len, see, &w->seen)) walk_stop(w, 103);
                sl_h2_block_reset(&w->block);
            }
        } else if (f.type == H2_SETTINGS && !(f.flags & H2_ACK)) {
            const uint32_t wrong = sl_h2_read_settings(payload, f.length, &w->settings, &why);
            if (wrong) walk_stop(w, 200 + wrong);
            fold(w, w->settings.window ^ (uint64_t)w->settings.max_streams << 32);
        } else if (f.type == H2_DATA) {
            for (size_t i = 0; i < content_len; i++) fold(w, content[i]);
        }
        free(exact);
        at += (size_t)size;
    }
    memmove(w->held, w->held + at, w->len - at);
    w->len -= at;
}

static void fuzz_frames(void) {
    uint8_t wire[2048];
    size_t n = 0;
    uint8_t settings[12];
    sl_h2_write_setting(settings, H2_SET_MAX_STREAMS, 100);
    sl_h2_write_setting(settings + 6, H2_SET_WINDOW, 65536);
    static const uint8_t BLOCK[] = {0x88, 0x40, 0x01, 'a', 0x01, 'b', 0x5f, 0x87, 0x49, 0x50, 0x95, 0x9c, 0x2a, 0x56, 0xff};
    static const uint8_t WEIGHTED[] = {2, 0, 0, 0, 0, 16, 0x88, 0xbe, 0, 0};
    static const uint8_t PADDED[] = {4, 'd', 'a', 't', 'a', 0, 0, 0, 0};
    static const uint8_t GOAWAY[] = {0, 0, 0, 3, 0, 0, 0, 0, 'b', 'y', 'e'};
    static const uint8_t WINDOW[] = {0, 0, 0x10, 0};
    static const uint8_t RESET[] = {0, 0, 0, 8};
    n += frame(wire + n, 12, H2_SETTINGS, 0, 0, settings);
    n += frame(wire + n, 0, H2_SETTINGS, H2_ACK, 0, NULL);
    n += frame(wire + n, 4, H2_HEADERS, 0, 1, BLOCK);
    n += frame(wire + n, 3, H2_CONTINUATION, 0, 1, BLOCK + 4);
    n += frame(wire + n, sizeof BLOCK - 7, H2_CONTINUATION, H2_END_HEADERS, 1, BLOCK + 7);
    n += frame(wire + n, sizeof PADDED, H2_DATA, H2_PADDED, 1, PADDED);
    n += frame(wire + n, 8, H2_PING, 0, 0, "pingpong");
    n += frame(wire + n, sizeof WEIGHTED, H2_HEADERS, H2_END_HEADERS | H2_END_STREAM | H2_PADDED | H2_HAS_PRIORITY, 3, WEIGHTED);
    n += frame(wire + n, sizeof WINDOW, H2_WINDOW_UPDATE, 0, 0, WINDOW);
    n += frame(wire + n, 5, H2_PRIORITY, 0, 3, "\0\0\0\1\x10");
    n += frame(wire + n, 3, 0x42, 0, 9, "???");
    n += frame(wire + n, sizeof RESET, H2_RST_STREAM, 0, 3, RESET);
    n += frame(wire + n, 0, H2_DATA, H2_END_STREAM, 1, NULL);
    n += frame(wire + n, sizeof GOAWAY, H2_GOAWAY, 0, 0, GOAWAY);
    n = mutate(wire, n, sizeof wire);

    static Walk whole, cut;
    walk_start(&whole);
    walk_feed(&whole, wire, n);
    walk_start(&cut);
    for (size_t at = 0; at < n;) {
        size_t piece = 1 + next() % 24;
        if (piece > n - at) piece = n - at;
        walk_feed(&cut, wire + at, piece);
        at += piece;
    }
    if (whole.seen.hash != cut.seen.hash || whole.over != cut.over || (!whole.over && whole.len != cut.len)) {
        fprintf(stderr, "FAILED h2 fuzz: frames cut into pieces came out differently\n");
        exit(1);
    }
    walk_end(&whole);
    walk_end(&cut);
}

int main(int argc, char **argv) {
    const long rounds = argc > 1 ? atol(argv[1]) : 100000;
    hpack_units();
    frame_units();
    if (failed) {
        printf("%d of %d checks of HPACK and frames failed\n", failed, failed + passed);
        return 1;
    }
    HpackEncoder e;
    HpackDecoder d;
    sl_hpack_encoder_init(&e, 4096);
    sl_hpack_decoder_init(&d, 4096);
    for (long i = 0; i < rounds; i++) {
        fuzz_round_trip(&e, &d);
        fuzz_block();
        fuzz_frames();
    }
    sl_hpack_encoder_free(&e);
    sl_hpack_decoder_free(&d);
    printf("%d checks of HPACK and frames, and %ld rounds of each fuzzed\n", passed, rounds);
    return 0;
}
