/*
 * SHA-1's block function (FIPS 180-4), for what still asks for SHA-1 by name: the WebSocket handshake in websocket.h, and `crypto.sha1`, HMAC and one-time codes in
 * sl_crypto.c. Each includes this, so there's one copy to read, and neither library has to link the other. It's `static`, so a program that doesn't reach it doesn't
 * keep it. A hash starts from 0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476 and 0xC3D2E1F0.
 */
#ifndef SLOPPY_SHA1_H
#define SLOPPY_SHA1_H

#include <stdint.h>

static void sl_sha1_block(uint32_t h[5], const unsigned char *block) {
    uint32_t w[80];
    for (int i = 0; i < 16; i++) w[i] = (uint32_t)block[4 * i] << 24 | (uint32_t)block[4 * i + 1] << 16 | (uint32_t)block[4 * i + 2] << 8 | block[4 * i + 3];
    for (int i = 16; i < 80; i++) {
        const uint32_t x = w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16];
        w[i] = x << 1 | x >> 31;
    }
    uint32_t a = h[0], b = h[1], c = h[2], d = h[3], e = h[4];
    for (int i = 0; i < 80; i++) {
        uint32_t f, k;
        if (i < 20) {
            f = (b & c) | (~b & d);
            k = 0x5A827999;
        } else if (i < 40) {
            f = b ^ c ^ d;
            k = 0x6ED9EBA1;
        } else if (i < 60) {
            f = (b & c) | (b & d) | (c & d);
            k = 0x8F1BBCDC;
        } else {
            f = b ^ c ^ d;
            k = 0xCA62C1D6;
        }
        const uint32_t t = (a << 5 | a >> 27) + f + e + k + w[i];
        e = d;
        d = c;
        c = b << 30 | b >> 2;
        b = a;
        a = t;
    }
    h[0] += a;
    h[1] += b;
    h[2] += c;
    h[3] += d;
    h[4] += e;
}

#endif
