/*
 * Mutated responses and URLs straight into the parser, under ASan and UBSan, each in an allocation of exactly its size, so that reading one byte past the end hits a redzone. What
 * comes out has to be the same for any way of cutting what goes in, since a socket can cut it anywhere.
 *
 *   fuzz ROUNDS
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "fetch.h"
#include "websocket.h"

static uint64_t state = 0x853c49e6748fea9bull;
static uint64_t next(void) {
    state ^= state << 13;
    state ^= state >> 7;
    state ^= state << 17;
    return state;
}

static const char *const HEADS[] = {
    "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nX-A: b\r\n\r\n",
    "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n",
    "HTTP/1.0 200 OK\r\nConnection: keep-alive\r\nContent-Length: 0\r\n\r\n",
    "HTTP/1.1 204\r\n\r\n",
    "HTTP/1.1 301 Moved\r\nLocation: /x\r\nConnection: close, x\r\nContent-Length: 18\r\nContent-Length: 18\r\n\r\n",
};
static const char *const CHUNKS[] = {
    "5\r\nhello\r\n6;a=b\r\n world\r\n0\r\nT: v\r\nU:\r\n\r\n",
    "0\r\n\r\n",
    "0000000000000001\r\nx\r\n0\r\n\r\n",
    "FFFFFFFFFFFFFFFF\r\nx\r\n",
    "3;a=\"x\\\"y\";b\r\nabc\r\n0\r\n\r\n",
};
static const char *const URLS[] = {
    "http://example.com/a/b?c=d#e",
    "https://EXAMPLE.com:8443",
    "http://[::1]:80/",
    "http://127.0.0.1/%41",
    "https://a-b_c.example.com?x=[1]",
    "http://u:p@host/",
    "http://0x7f.1/",
};

static char *mutated(const char *seed, size_t *out_len) {
    size_t len = strlen(seed);
    char *text = malloc(len + 16);
    memcpy(text, seed, len);
    const int changes = (int)(next() % 6);
    for (int i = 0; i < changes && len > 0; i++) {
        const size_t at = next() % len;
        switch (next() % 4) {
        case 0: text[at] = (char)next(); break;
        case 1: text[at] = "\r\n:; 0\xff\t"[next() % 8]; break;
        case 2:
            memmove(text + at, text + at + 1, len - at - 1);
            len--;
            break;
        case 3:
            if (len < strlen(seed) + 15) {
                memmove(text + at + 1, text + at, len - at);
                text[at] = (char)next();
                len++;
            }
            break;
        }
    }
    /* Exactly its size, which is what a redzone needs. */
    char *exact = malloc(len ? len : 1);
    memcpy(exact, text, len);
    free(text);
    *out_len = len;
    return exact;
}

static void fuzz_head(void) {
    size_t len;
    char *text = mutated(HEADS[next() % (sizeof HEADS / sizeof *HEADS)], &len);
    size_t from = 0;
    const int64_t all_at_once = sl_fetch_scan_head(text, len, &from);
    /* In pieces, the same answer. */
    from = 0;
    int64_t in_pieces = 0;
    for (size_t have = 1; have <= len; have += 1 + next() % 4) {
        in_pieces = sl_fetch_scan_head(text, have, &from);
        if (in_pieces != 0) break;
    }
    if (in_pieces == 0) in_pieces = sl_fetch_scan_head(text, len, &from);
    if (in_pieces != all_at_once) {
        fprintf(stderr, "FAILED fuzz: a head scanned in pieces came to %lld, and all at once to %lld\n", (long long)in_pieces, (long long)all_at_once);
        exit(1);
    }
    FetchHead head;
    /* What the scanner lets through, and what it wouldn't, since the parser has to be safe on its own. */
    (void)sl_fetch_parse_head(text, all_at_once > 0 ? (size_t)all_at_once : len, &head);
    if (all_at_once > 0 && !sl_fetch_parse_head(text, (size_t)all_at_once, &head) && (head.status < 100 || head.status > 999)) {
        fprintf(stderr, "FAILED fuzz: status %d got through\n", head.status);
        exit(1);
    }
    free(text);
}

static bool run_chunks(const char *text, size_t len, bool cut, char *out, size_t *out_len, char *tail, size_t *tail_len, const char **wrong) {
    FetchChunks chunks = {0};
    size_t at = 0;
    *out_len = *tail_len = 0;
    *wrong = NULL;
    while (at < len && !chunks.done) {
        size_t piece = cut ? 1 + next() % 8 : len - at;
        if (piece > len - at) piece = len - at;
        size_t off = 0;
        /* What a piece has to be in an allocation of its own. */
        char *exact = malloc(piece);
        memcpy(exact, text + at, piece);
        while (off < piece && !chunks.done) {
            size_t used = 0, run = 0;
            const char *from = NULL;
            *wrong = sl_fetch_chunks(&chunks, exact + off, piece - off, 4096, &used, &from, &run);
            if (*wrong) {
                free(exact);
                return false;
            }
            if (run) {
                memcpy(out + *out_len, from, run);
                *out_len += run;
            }
            /* The trailers it read are in what it was given, and wholly in what it used. */
            if (chunks.tail_len && (chunks.tail < exact + off || chunks.tail + chunks.tail_len > exact + off + used)) {
                fprintf(stderr, "FAILED fuzz: trailers outside what was read\n");
                exit(1);
            }
            if (chunks.tail_len) memcpy(tail + *tail_len, chunks.tail, chunks.tail_len);
            *tail_len += chunks.tail_len;
            off += used;
        }
        free(exact);
        at += off;
    }
    return chunks.done;
}

static void fuzz_chunks(void) {
    size_t len;
    char *text = mutated(CHUNKS[next() % (sizeof CHUNKS / sizeof *CHUNKS)], &len);
    char whole[256], cut[256], whole_tail[256], cut_tail[256];
    size_t whole_len, cut_len, whole_tail_len, cut_tail_len;
    const char *whole_wrong, *cut_wrong;
    const bool whole_done = run_chunks(text, len, false, whole, &whole_len, whole_tail, &whole_tail_len, &whole_wrong);
    const bool cut_done = run_chunks(text, len, true, cut, &cut_len, cut_tail, &cut_tail_len, &cut_wrong);
    if (whole_done != cut_done || !whole_wrong != !cut_wrong || (whole_done && (whole_len != cut_len || memcmp(whole, cut, whole_len) != 0))) {
        fprintf(stderr, "FAILED fuzz: chunks cut into pieces came out differently\n");
        exit(1);
    }
    if (whole_done && (whole_tail_len != cut_tail_len || memcmp(whole_tail, cut_tail, whole_tail_len) != 0)) {
        fprintf(stderr, "FAILED fuzz: trailers cut into pieces came out differently\n");
        exit(1);
    }
    free(text);
}

/* The trailers kept are the lines as sent, without the blank line after them. */
static void exact_trailers(void) {
    static const char text[] = "5\r\nhello\r\n0\r\ngrpc-status: 0\r\nX:\r\n\r\n";
    char body[64], tail[64];
    size_t body_len, tail_len;
    const char *wrong;
    for (int cut = 0; cut < 2; cut++) {
        if (!run_chunks(text, sizeof text - 1, cut, body, &body_len, tail, &tail_len, &wrong) || tail_len != 20 || memcmp(tail, "grpc-status: 0\r\nX:\r\n", 20) != 0) {
            fprintf(stderr, "FAILED trailers: got %zu bytes of them\n", tail_len);
            exit(1);
        }
    }
}

/* What http.c's `sl_http_dechunk` takes and refuses, whole and cut into pieces: an extension's syntax, a size's digits, and framing out of all proportion to the
 * data, which is 16 bytes a chunk and two for each byte past what extensions can add, up to 16 KiB. */
static void known_chunks(void) {
    static char ext_4000[4100], ext_after_data[60000], ext_too_much[30000];
    char x[4001];
    memset(x, 'x', 4000);
    x[4000] = 0;
    /* Each is a chunk of one byte with 4006 bytes of line, 3990 more than it allows for: four are 15960, and a fifth would be past it. */
    char one[4100];
    snprintf(one, sizeof one, "1;a=%s\r\nx\r\n", x);
    snprintf(ext_4000, sizeof ext_4000, "%s0\r\n\r\n", one);
    int n = 0;
    for (int i = 0; i < 4; i++) n += snprintf(ext_after_data + n, sizeof ext_after_data - n, "%s", one);
    /* A chunk of 10000 bytes allows for 20016, which takes it back to nothing, so four more are fine. */
    n += snprintf(ext_after_data + n, sizeof ext_after_data - n, "2710\r\n");
    memset(ext_after_data + n, 'y', 10000);
    n += 10000;
    n += snprintf(ext_after_data + n, sizeof ext_after_data - n, "\r\n");
    for (int i = 0; i < 4; i++) n += snprintf(ext_after_data + n, sizeof ext_after_data - n, "%s", one);
    snprintf(ext_after_data + n, sizeof ext_after_data - n, "0\r\n\r\n");
    n = 0;
    for (int i = 0; i < 5; i++) n += snprintf(ext_too_much + n, sizeof ext_too_much - n, "%s", one);
    snprintf(ext_too_much + n, sizeof ext_too_much - n, "0\r\n\r\n");
    static const struct {
        const char *text;
        bool taken;
    } CASES[] = {
        {"1;a\r\nx\r\n0\r\n\r\n", true},
        {"1;a=b;c=\"d e\\\"\";f\r\nx\r\n0\r\n\r\n", true},
        {"1;a=\"\"\r\nx\r\n0\r\n\r\n", true},
        {"1; a=b\r\nx\r\n0\r\n\r\n", false},
        {"1;a =b\r\nx\r\n0\r\n\r\n", false},
        {"1;a= b\r\nx\r\n0\r\n\r\n", false},
        {"1;=b\r\nx\r\n0\r\n\r\n", false},
        {"1;a=\r\nx\r\n0\r\n\r\n", false},
        {"1;\r\nx\r\n0\r\n\r\n", false},
        {"1;a;\r\nx\r\n0\r\n\r\n", false},
        {"1;a=b=c\r\nx\r\n0\r\n\r\n", false},
        {"1;a=\"b\r\nx\r\n0\r\n\r\n", false},
        {"1;a=\"b\"c\r\nx\r\n0\r\n\r\n", false},
        {"1;a=\"b\\\r\nx\r\n0\r\n\r\n", false},
        {"1;a=\"\x7f\"\r\nx\r\n0\r\n\r\n", false},
        {"0;a=b\r\n\r\n", true},
        {"0000000000000001\r\nx\r\n0\r\n\r\n", true},
        {"00000000000000001\r\nx\r\n0\r\n\r\n", false},
        {"000000000000000000000\r\n\r\n", false},
        {ext_4000, true},
        {ext_after_data, true},
        {ext_too_much, false},
    };
    static char body[65536], tail[4096];
    for (size_t i = 0; i < sizeof CASES / sizeof *CASES; i++) {
        for (int cut = 0; cut < 2; cut++) {
            size_t body_len, tail_len;
            const char *wrong;
            const bool taken = run_chunks(CASES[i].text, strlen(CASES[i].text), cut, body, &body_len, tail, &tail_len, &wrong);
            if (taken != CASES[i].taken) {
                fprintf(stderr, "FAILED chunks: case %zu was %s%s%s\n", i, taken ? "taken" : "refused", wrong ? ": " : "", wrong ? wrong : "");
                exit(1);
            }
        }
    }
}

/* The most header lines a head can have, and one more. */
static void most_headers(void) {
    static char head[16384];
    for (int lines = FETCH_MAX_HEADERS; lines <= FETCH_MAX_HEADERS + 1; lines++) {
        int n = snprintf(head, sizeof head, "HTTP/1.1 200 OK\r\n");
        for (int i = 0; i < lines; i++) n += snprintf(head + n, sizeof head - n, "X-%d: %d\r\n", i, i);
        n += snprintf(head + n, sizeof head - n, "\r\n");
        FetchHead parsed;
        const char *wrong = sl_fetch_parse_head(head, (size_t)n, &parsed);
        if (!wrong != (lines == FETCH_MAX_HEADERS)) {
            fprintf(stderr, "FAILED headers: %d of them were %s\n", lines, wrong ? wrong : "taken");
            exit(1);
        }
    }
}

/* The mask a word at a time against a byte at a time, for any length, any start in memory, and any offset into the key. */
static void masks(void) {
    static uint8_t by_word[1100], by_byte[1100];
    for (int round = 0; round < 20000; round++) {
        const size_t start = next() % 8, len = next() % 1000, offset = next() % 8;
        uint8_t mask[4];
        for (int i = 0; i < 4; i++) mask[i] = (uint8_t)next();
        for (size_t i = 0; i < len; i++) by_word[start + i] = by_byte[start + i] = (uint8_t)next();
        ws_mask(by_word + start, len, mask, offset);
        for (size_t i = 0; i < len; i++) by_byte[start + i] ^= mask[(i + offset) & 3];
        if (memcmp(by_word + start, by_byte + start, len) != 0) {
            fprintf(stderr, "FAILED masks: %zu bytes from %zu, %zu into the key\n", len, start, offset);
            exit(1);
        }
    }
}

static void fuzz_url(void) {
    size_t len;
    char *text = mutated(URLS[next() % (sizeof URLS / sizeof *URLS)], &len);
    FetchUrl url;
    if (!sl_fetch_parse_url(text, len, &url)) {
        /* What gets through can't have anything in it that would split a request's line. */
        for (size_t i = url.target_at; i < url.target_at + url.target_len; i++) {
            if ((unsigned char)text[i] <= 0x20 || (unsigned char)text[i] >= 0x7f) {
                fprintf(stderr, "FAILED fuzz: a URL's target has byte %d in it\n", (unsigned char)text[i]);
                exit(1);
            }
        }
        for (const char *at = url.host; *at; at++) {
            if ((unsigned char)*at <= 0x20 || *at == '/' || *at == '@') {
                fprintf(stderr, "FAILED fuzz: a URL's host has byte %d in it\n", (unsigned char)*at);
                exit(1);
            }
        }
    }
    free(text);
}

int main(int argc, char **argv) {
    const long rounds = argc > 1 ? atol(argv[1]) : 100000;
    exact_trailers();
    known_chunks();
    most_headers();
    masks();
    for (long i = 0; i < rounds; i++) {
        fuzz_head();
        fuzz_chunks();
        fuzz_url();
    }
    printf("fuzzed %ld of each\n", rounds);
    return 0;
}
