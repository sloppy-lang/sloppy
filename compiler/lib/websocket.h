/*
 * What both ends of a WebSocket share (RFC 6455): the handshake's key, reading frames into messages, and writing a frame's head. http.c is the server and fetch.c the client, and
 * each includes this. It's all `static`, so a program that never opens a socket keeps none of it: unreachable sections are dropped at link time. Nothing here reads or writes a socket:
 * each side has its own connection, and this only looks at what's in a buffer.
 */
#ifndef SLOPPY_WEBSOCKET_H
#define SLOPPY_WEBSOCKET_H

#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include "sl_sha1.h"
#include "sloppy.h"
#if defined(__APPLE__)
#include <stdlib.h> /* arc4random_buf */
#else
#include <sys/random.h>
#include <unistd.h>
#endif

/* Close codes, as RFC 6455 section 7.4.1 names them. */
enum {
    WS_NORMAL = 1000,
    WS_GOING_AWAY = 1001,
    WS_PROTOCOL = 1002,
    WS_UNSUPPORTED = 1003,
    WS_NO_STATUS = 1005, /* never sent: what a close with no code is taken as */
    WS_ABNORMAL = 1006,  /* never sent: the connection ended with no close at all */
    WS_INVALID = 1007,
    WS_POLICY = 1008,
    WS_TOO_BIG = 1009,
    WS_INTERNAL = 1011,
};

enum { WS_CONTINUATION = 0, WS_TEXT = 1, WS_BINARY = 2, WS_CLOSE = 8, WS_PING = 9, WS_PONG = 10 };

static const char WS_GUID[] = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

/* SHA-1 of the handshake's key, which is under two blocks. It only proves a server read the key. A block at a time, with the 1 bit and the length put in as it goes. */
static void ws_sha1(const uint8_t *data, size_t len, uint8_t out[20]) {
    uint32_t h[5] = {0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0};
    const uint64_t bits = (uint64_t)len * 8;
    size_t total = ((len + 8) / 64 + 1) * 64;
    for (size_t block = 0; block < total; block += 64) {
        uint8_t chunk[64];
        for (size_t i = 0; i < 64; i++) {
            const size_t at = block + i;
            if (at < len) {
                chunk[i] = data[at];
            } else if (at == len) {
                chunk[i] = 0x80;
            } else if (at >= total - 8) {
                chunk[i] = (uint8_t)(bits >> (8 * (total - 1 - at)));
            } else {
                chunk[i] = 0;
            }
        }
        sl_sha1_block(h, chunk);
    }
    for (int i = 0; i < 5; i++) {
        out[4 * i] = (uint8_t)(h[i] >> 24);
        out[4 * i + 1] = (uint8_t)(h[i] >> 16);
        out[4 * i + 2] = (uint8_t)(h[i] >> 8);
        out[4 * i + 3] = (uint8_t)h[i];
    }
}

/* RFC 4648's standard alphabet, with padding, as the handshake's headers use. `out` has room for 4 bytes per 3, rounded up, and a NUL. */
static size_t ws_base64(const uint8_t *in, size_t len, char *out) {
    const size_t n = sl_base64_into(out, in, len, false, true);
    out[n] = 0;
    return n;
}

/* Whether a client's `Sec-WebSocket-Key` is what it has to be: 16 bytes in base64, so 22 characters and `==`, the last character with nothing in its low bits.
 * 24 characters with no padding would be 18 bytes. */
static bool ws_key_ok(const char *key, size_t len) {
    char bytes[18];
    return len == 24 && sl_unbase_into((const unsigned char *)key, 24, 6, bytes) == 16;
}

/* What `Sec-WebSocket-Accept` has to say for a key: 28 characters and a NUL. */
static void ws_accept(const char *key, size_t len, char out[29]) {
    uint8_t joined[64 + sizeof WS_GUID];
    if (len > 64) len = 64;
    memcpy(joined, key, len);
    memcpy(joined + len, WS_GUID, sizeof WS_GUID - 1);
    uint8_t hash[20];
    ws_sha1(joined, len + sizeof WS_GUID - 1, hash);
    ws_base64(hash, 20, out);
}

/* The system's secure source, for a client's key and its masks. A mask only stops what a page sends from being made to look like something else to a proxy, which needs
 * it unpredictable, so masks come from the same source, a few hundred at a time. A forked process mustn't use what's left over, as its parent and siblings have the same. */
static void ws_random(void *out, size_t len) {
#if defined(__APPLE__)
    arc4random_buf(out, len);
#else
    static _Thread_local uint8_t pool[256];
    static _Thread_local size_t left;
    static _Thread_local pid_t owner;
    if (owner != getpid()) {
        owner = getpid();
        left = 0;
    }
    uint8_t *to = out;
    while (len > 0) {
        if (left == 0) {
            size_t got = 0;
            while (got < sizeof pool) {
                const ssize_t n = getrandom(pool + got, sizeof pool - got, 0);
                if (n < 0) abort(); /* only before the kernel has any entropy at all, which a running program has long passed */
                got += (size_t)n;
            }
            left = sizeof pool;
        }
        const size_t take = len < left ? len : left;
        memcpy(to, pool + sizeof pool - left, take);
        memset(pool + sizeof pool - left, 0, take);
        left -= take;
        to += take;
        len -= take;
    }
#endif
}

/* UTF-8 as RFC 3629 defines it: no overlong forms, no surrogates and nothing past U+10FFFF, as a text message must be. */
static bool ws_utf8_ok(const uint8_t *s, size_t n) {
    size_t i = 0;
    while (i < n) {
        const uint8_t b = s[i];
        if (b < 0x80) {
            i++;
            continue;
        }
        size_t more;
        uint32_t cp, least;
        if ((b & 0xE0) == 0xC0) {
            more = 1, cp = b & 0x1F, least = 0x80;
        } else if ((b & 0xF0) == 0xE0) {
            more = 2, cp = b & 0x0F, least = 0x800;
        } else if ((b & 0xF8) == 0xF0) {
            more = 3, cp = b & 0x07, least = 0x10000;
        } else {
            return false;
        }
        if (i + more >= n) return false;
        for (size_t k = 1; k <= more; k++) {
            if ((s[i + k] & 0xC0) != 0x80) return false;
            cp = cp << 6 | (s[i + k] & 0x3F);
        }
        if (cp < least || cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF)) return false;
        i += more + 1;
    }
    return true;
}

/* A code that can go in a close frame, from either side. 1004 to 1006 and 1015 are reserved, and what's below 3000 and unassigned can't be used. */
static bool ws_close_code_ok(int code) { return (code >= 1000 && code <= 1003) || (code >= 1007 && code <= 1014) || (code >= 3000 && code <= 4999); }

/* A frame's head, ready to go in front of `len` bytes of payload. `mask`, for a client, is 4 bytes and goes in it; a server's frames have none. Up to 14 bytes. */
static size_t ws_frame_head(uint8_t out[14], int opcode, uint64_t len, const uint8_t *mask) {
    size_t n = 0;
    out[n++] = (uint8_t)(0x80 | opcode);
    const uint8_t masked = mask ? 0x80 : 0;
    if (len < 126) {
        out[n++] = (uint8_t)(masked | len);
    } else if (len <= 0xFFFF) {
        out[n++] = masked | 126;
        out[n++] = (uint8_t)(len >> 8);
        out[n++] = (uint8_t)len;
    } else {
        out[n++] = masked | 127;
        for (int i = 7; i >= 0; i--) out[n++] = (uint8_t)(len >> (8 * i));
    }
    if (mask) {
        memcpy(out + n, mask, 4);
        n += 4;
    }
    return n;
}

/* XORs `len` bytes with a mask, from `offset` into it, 8 bytes at a time: over 64 MiB that's 30 GB/s, where a loop over bytes is 2.7 from gcc, which doesn't
 * vectorize it, and 5 from clang. memcpy is how a word is read and written wherever `d` is, and compilers make it one load or store. */
static void ws_mask(uint8_t *d, size_t len, const uint8_t mask[4], size_t offset) {
    uint8_t turned[8];
    for (size_t i = 0; i < 8; i++) turned[i] = mask[(i + offset) & 3];
    uint64_t word;
    memcpy(&word, turned, 8);
    size_t i = 0;
    for (; len - i >= 8; i += 8) {
        uint64_t here;
        memcpy(&here, d + i, 8);
        here ^= word;
        memcpy(d + i, &here, 8);
    }
    for (; i < len; i++) d[i] ^= turned[i & 7];
}

/* A reader's progress: a message being assembled from its fragments, which control frames can come between. */
typedef struct WsReader {
    bool from_client; /* so its frames must be masked, and a server's must not be */
    int64_t max_message;
    int kind; /* WS_TEXT or WS_BINARY while a message has more to come, and 0 between them */
    uint8_t *message;
    size_t message_len, message_cap;
    size_t last_taken; /* the size, with its NUL, of the last message that took its buffer with it, to start the next one in fragments at */
    /* A data frame's payload is added to the message as it arrives, not once all of it has: what's still to come of it, whether it ends the message, and
     * its mask and how far into it. */
    uint64_t left;
    bool fin, masked;
    uint8_t mask[4];
    size_t mask_at;
    /* For text, how much of the message is known to be UTF-8, checked as it comes, and whether some of it isn't, which is said once the message has all come,
     * as when it was checked all at once at its end. */
    size_t checked;
    bool bad_text;
} WsReader;

typedef enum WsStep {
    WS_MORE,     /* needs `*need` bytes in all, from where it was given, or with `*used` more than 0, took a fragment and wants calling again */
    WS_MESSAGE,  /* a whole message, in `message`, of `*kind` */
    WS_GOT_PING, /* `*control` is its payload, to send back */
    WS_GOT_PONG,
    WS_GOT_CLOSE, /* `*code`, and `*control` is its reason */
    WS_FAILED,    /* `*code` says why, to close with */
} WsStep;

static void ws_reader_free(WsReader *r) {
    free(r->message);
    r->message = NULL;
    r->message_len = r->message_cap = r->last_taken = 0;
    r->kind = 0;
}

/* What a reader keeps of its message buffer from one message to the next. Up to this, the buffer stays, so a stream of small messages needs no allocation for
 * each. Past it, the buffer goes with the message (`ws_take_message`) or is freed, so a socket that once had a large message doesn't hold that much for as long as it
 * stays open: 200 idle sockets that had 4 MiB each held 4.2 MB apiece. A stream of large messages costs no more than it did, as each was copied out into a
 * block of its own anyway, and that copy is what's saved. One in fragments starts as large as the last one that went (`last_taken`): doubling its way up from
 * nothing instead made 100 KB in four fragments cost 80% more than with a buffer kept. */
#define WS_KEPT 65536

/* A message that was read and won't be handed over, as this side has closed or the message broke a rule. */
static void ws_drop_message(WsReader *r) {
    r->message_len = 0;
    r->left = 0;
    if (r->message_cap > WS_KEPT) {
        free(r->message);
        r->message = NULL;
        r->message_cap = 0;
    }
}

/* The message that was read, as a string. A large one is the buffer itself, cut to its length, and the next message starts with none. */
static SlString *ws_take_message(WsReader *r) {
    if (r->message_cap <= WS_KEPT) {
        SlString *out = sl_string_copy((const char *)r->message, (int64_t)r->message_len);
        r->message_len = 0;
        r->last_taken = 0;
        return out;
    }
    uint8_t *bytes = r->message;
    if (r->message_cap > r->message_len + 1) {
        uint8_t *smaller = realloc(bytes, r->message_len + 1);
        if (smaller) bytes = smaller;
    }
    bytes[r->message_len] = 0; /* there's always room: see where it grows */
    SlString *out = sl_string_take((char *)bytes, (int64_t)r->message_len);
    r->last_taken = r->message_len + 1;
    r->message = NULL;
    r->message_len = r->message_cap = 0;
    return out;
}

/* How much a side's buffer needs to hold of a data frame's payload still to come, at most: it's added to the message a piece at a time, so a frame of any size needs
 * no buffer of its size, nor a copy of all of it at once, which held the thread for 100 ms at 256 MiB. */
#define WS_FRAME_PIECE (256 * 1024)

/* Checks the text that's come since the last look: up to where a character may still be coming, or with `all`, to its end. */
static bool ws_utf8_more(WsReader *r, bool all) {
    size_t end = r->message_len;
    if (!all) {
        for (int back = 0; back < 4 && end > r->checked && (r->message[end - 1] & 0xC0) == 0x80; back++) end--;
        if (end > r->checked && r->message[end - 1] >= 0xC0) end--;
    }
    if (!ws_utf8_ok(r->message + r->checked, end - r->checked)) return false;
    r->checked = end;
    return true;
}

/* Adds what's here of the current data frame's payload to the message, unmasked: WS_MORE, having taken all of `d`, until it's all come, then as `ws_read_frame`.
 * `d` can be where it goes in the message already, as `ws_rest_at` says. */
static WsStep ws_read_rest(WsReader *r, const uint8_t *d, size_t have, size_t *used, size_t *need, int *kind, int *code) {
    const size_t n = have < r->left ? have : (size_t)r->left;
    if (n) {
        uint8_t *into = r->message + r->message_len;
        if (into != d) memcpy(into, d, n);
        if (r->masked) ws_mask(into, n, r->mask, r->mask_at);
        r->mask_at += n;
        r->message_len += n;
        r->left -= n;
        *used += n;
        if (r->kind == WS_TEXT && !r->bad_text && !ws_utf8_more(r, false)) r->bad_text = true;
    }
    if (r->left) {
        *need = r->left < WS_FRAME_PIECE ? (size_t)r->left : WS_FRAME_PIECE;
        return WS_MORE;
    }
    *need = 0;
    if (!r->fin) return WS_MORE;
    *kind = r->kind;
    r->kind = 0;
    if (*kind == WS_TEXT && (r->bad_text || !ws_utf8_more(r, true))) {
        *code = WS_INVALID;
        return WS_FAILED;
    }
    return WS_MESSAGE;
}

/* Where the rest of a large data frame's payload can be read to, straight into its message, once nothing is waiting in the side's buffer, and how much of it at
 * most: NULL between frames, or with less than WS_IN_PLACE to come. Read through the buffer instead, a frame's payload was there and in the message both, so a peer
 * that stopped part way held up to twice what it sent, and it cost a copy. What's left of a frame under WS_IN_PLACE comes through the buffer with what follows
 * it, so frames of 64 KiB still take one read for several, and the buffer needs no more than about twice that. Then it's `ws_read_rest` with it. */
#define WS_IN_PLACE 65536
static uint8_t *ws_rest_at(WsReader *r, size_t *room) {
    if (r->left < WS_IN_PLACE) return NULL;
    *room = r->left < WS_FRAME_PIECE ? (size_t)r->left : WS_FRAME_PIECE;
    return r->message + r->message_len;
}

/* Reads one frame, or what's here of a data frame; `*used` is how much of `d` it took. A data frame's payload is unmasked as it's added to the message, a piece at a
 * time if it comes in pieces. A control frame is read once all of it is there, and its payload is unmasked where it is and stays in `d`, at `*control`, until the next
 * call. */
static WsStep ws_read_frame(WsReader *r, uint8_t *d, size_t have, size_t *used, size_t *need, int *kind, int *code, const uint8_t **control, size_t *control_len) {
    *used = 0;
    if (r->left) return ws_read_rest(r, d, have, used, need, kind, code);
    if (have < 2) {
        *need = 2;
        return WS_MORE;
    }
    const bool fin = d[0] & 0x80;
    const int opcode = d[0] & 0x0F;
    const bool masked = d[1] & 0x80;
    uint64_t len = d[1] & 0x7F;
    size_t head = 2;
    *code = WS_PROTOCOL;
    if (d[0] & 0x70) return WS_FAILED; /* no extension was agreed, so nothing can use these */
    if (masked != r->from_client) return WS_FAILED;
    if (len == 126) {
        head = 4;
    } else if (len == 127) {
        head = 10;
    }
    head += masked ? 4 : 0;
    if (have < head) {
        *need = head;
        return WS_MORE;
    }
    if (len == 126) {
        len = (uint64_t)d[2] << 8 | d[3];
    } else if (len == 127) {
        len = 0;
        for (int i = 0; i < 8; i++) len = len << 8 | d[2 + i];
        if (len >> 63) return WS_FAILED;
    }
    const bool is_control = opcode & 0x08;
    if (is_control) {
        if (!fin || len > 125) return WS_FAILED;
        if (opcode != WS_CLOSE && opcode != WS_PING && opcode != WS_PONG) return WS_FAILED;
    } else {
        if (opcode != WS_CONTINUATION && opcode != WS_TEXT && opcode != WS_BINARY) return WS_FAILED;
        if (opcode == WS_CONTINUATION && r->kind == 0) return WS_FAILED; /* nothing to carry on */
        if (opcode != WS_CONTINUATION && r->kind != 0) return WS_FAILED; /* the last one isn't over */
        if (len > (uint64_t)r->max_message || r->message_len + len > (uint64_t)r->max_message) {
            *code = WS_TOO_BIG;
            *need = len > SIZE_MAX - head ? SIZE_MAX : head + (size_t)len; /* what to skip, to get to the frame after it */
            return WS_FAILED;
        }
    }
    if (is_control && (uint64_t)(have - head) < len) {
        *need = head + (size_t)len;
        return WS_MORE;
    }
    uint8_t *payload = d + head;
    if (is_control) {
        if (masked) ws_mask(payload, (size_t)len, d + head - 4, 0);
        *used = head + (size_t)len;
        *control = payload;
        *control_len = (size_t)len;
        if (opcode == WS_PING) return WS_GOT_PING;
        if (opcode == WS_PONG) return WS_GOT_PONG;
        if (len == 1) return WS_FAILED;
        if (len == 0) {
            *code = WS_NO_STATUS;
            return WS_GOT_CLOSE;
        }
        const int said = payload[0] << 8 | payload[1];
        if (!ws_close_code_ok(said)) return WS_FAILED;
        *control = payload + 2;
        *control_len = (size_t)len - 2;
        if (!ws_utf8_ok(*control, *control_len)) {
            *code = WS_INVALID;
            return WS_FAILED;
        }
        *code = said;
        return WS_GOT_CLOSE;
    }
    if (opcode != WS_CONTINUATION) {
        r->kind = opcode;
        r->checked = 0;
        r->bad_text = false;
    }
    /* With a byte more for a NUL, so a large message can become a string as it is. */
    const size_t needed = r->message_len + (size_t)len + 1;
    if (needed > r->message_cap) {
        /* Grown before its payload has come, so a frame that says it's bigger than there could ever be memory for is refused here, as one past `max_message`. */
        if (len > SIZE_MAX / 4 || needed > SIZE_MAX / 4) {
            *code = WS_TOO_BIG;
            *need = len > SIZE_MAX - head ? SIZE_MAX : head + (size_t)len;
            return WS_FAILED;
        }
        size_t cap = r->message_cap ? r->message_cap : 256;
        while (cap < needed) cap *= 2;
        /* A message in fragments after a large one starts as large as that was, as the next is often much the same, rather than doubling its way there. */
        if (!fin && cap < r->last_taken) cap = r->last_taken;
        /* A message's last frame is all there is to come, and a large message takes its buffer with it, so that's all it gets. */
        if (fin && needed > WS_KEPT) cap = needed;
        uint8_t *grown = realloc(r->message, cap);
        if (!grown) {
            *code = WS_TOO_BIG;
            *need = head + (size_t)len; /* what to skip, as for one past `max_message` */
            return WS_FAILED;
        }
        r->message = grown;
        r->message_cap = cap;
    }
    /* All of it here, as small frames are: added at once, and text is checked once the message has all come. */
    if ((uint64_t)(have - head) >= len) {
        uint8_t *into = r->message + r->message_len;
        if (len) memcpy(into, payload, (size_t)len);
        if (masked) ws_mask(into, (size_t)len, d + head - 4, 0);
        r->message_len += (size_t)len;
        *used = head + (size_t)len;
        *need = 0;
        if (!fin) return WS_MORE;
        *kind = r->kind;
        r->kind = 0;
        if (*kind == WS_TEXT && (r->bad_text || !ws_utf8_more(r, true))) {
            *code = WS_INVALID;
            return WS_FAILED;
        }
        return WS_MESSAGE;
    }
    r->left = len;
    r->fin = fin;
    r->masked = masked;
    if (masked) memcpy(r->mask, d + head - 4, 4);
    r->mask_at = 0;
    *used = head;
    return ws_read_rest(r, payload, have - head, used, need, kind, code);
}

/* A close frame's payload: the code and as much of the reason as fits in 123 bytes, cut where a character starts. */
static size_t ws_close_payload(uint8_t out[125], int code, const char *reason, size_t reason_len) {
    if (code == WS_NO_STATUS) return 0;
    out[0] = (uint8_t)(code >> 8);
    out[1] = (uint8_t)code;
    if (reason_len > 123) {
        reason_len = 123;
        while (reason_len > 0 && ((uint8_t)reason[reason_len] & 0xC0) == 0x80) reason_len--;
    }
    memcpy(out + 2, reason, reason_len);
    return 2 + reason_len;
}

#endif
