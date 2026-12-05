/* The parts of `import std/mail` that go over every byte of a message: base64 and quoted-printable (RFC 2045), encoded words for headers (RFC 2047), folding, line
 * ends and dot-stuffing for SMTP (RFC 5321). What a message is made of, and SMTP itself, are in mail.slop. */
#include "sl_mail.h"

#include <stdio.h>
#include <string.h>
#include <time.h>

typedef struct Out {
    char *bytes;
    size_t len, cap;
} Out;

static void room_for(Out *o, size_t more) {
    if (o->len + more + 1 <= o->cap) return;
    size_t cap = o->cap ? o->cap : 64;
    while (cap < o->len + more + 1) cap *= 2;
    o->bytes = o->bytes ? sl_buf_grow(o->bytes, cap) : sl_buf_alloc(cap);
    o->cap = cap;
}

static void put(Out *o, const char *from, size_t len) {
    room_for(o, len);
    memcpy(o->bytes + o->len, from, len);
    o->len += len;
}

static void put_byte(Out *o, char c) {
    room_for(o, 1);
    o->bytes[o->len++] = c;
}

static SlString *done(Out *o) {
    room_for(o, 0);
    o->bytes[o->len] = 0;
    return sl_string_take(o->bytes, (int64_t)o->len);
}

static const char HEX[] = "0123456789ABCDEF";

/* With the runtime's encoder, 57 bytes at a time when it's in lines of 76 characters. */
static void put_base64(Out *o, const unsigned char *in, size_t len, bool lines) {
    room_for(o, len / 3 * 4 + 4 + (lines ? len / 57 * 2 + 2 : 0));
    const size_t line = lines ? 57 : len;
    for (size_t i = 0; i < len; i += line) {
        if (i > 0) {
            o->bytes[o->len++] = '\r';
            o->bytes[o->len++] = '\n';
        }
        o->len += sl_base64_into(o->bytes + o->len, in + i, len - i < line ? len - i : line, false, true);
    }
}

SlString *sl_mail_base64(const SlString *data, bool lines) {
    Out o = {0};
    put_base64(&o, (const unsigned char *)data->bytes, (size_t)data->len, lines);
    return done(&o);
}

/* Not the runtime's decoder, which is strict: this skips spaces and line breaks, which a server's challenge can have, and doesn't check the last character's bits. */
static int value_of(unsigned char c) {
    if (c >= 'A' && c <= 'Z') return c - 'A';
    if (c >= 'a' && c <= 'z') return c - 'a' + 26;
    if (c >= '0' && c <= '9') return c - '0' + 52;
    if (c == '+') return 62;
    if (c == '/') return 63;
    return -1;
}

SlString *sl_mail_from_base64(const SlString *text) {
    Out o = {0};
    room_for(&o, (size_t)text->len / 4 * 3 + 3);
    uint32_t group = 0;
    int have = 0, padding = 0;
    for (int64_t i = 0; i < text->len; i++) {
        const unsigned char c = (unsigned char)text->bytes[i];
        if (c == ' ' || c == '\t' || c == '\r' || c == '\n') continue;
        if (c == '=') {
            padding++;
            continue;
        }
        const int v = value_of(c);
        if (v < 0 || padding) {
            sl_buf_free(o.bytes);
            return NULL;
        }
        group = group << 6 | (uint32_t)v;
        if (++have == 4) {
            o.bytes[o.len++] = (char)(group >> 16);
            o.bytes[o.len++] = (char)(group >> 8);
            o.bytes[o.len++] = (char)group;
            group = 0;
            have = 0;
        }
    }
    if (have == 1 || padding > 2 || (padding && (have + padding) % 4 != 0)) {
        sl_buf_free(o.bytes);
        return NULL;
    }
    if (have == 2) o.bytes[o.len++] = (char)(group >> 4);
    if (have == 3) {
        o.bytes[o.len++] = (char)(group >> 10);
        o.bytes[o.len++] = (char)(group >> 2);
    }
    return sl_string_make_valid(done(&o)); /* it's read as text, which a server's bytes may not be */
}

/* Each line break, whether `\n`, `\r\n` or a `\r` alone, is one `\r\n`. */
static size_t line_break_at(const char *bytes, size_t len, size_t i) {
    if (bytes[i] == '\n') return 1;
    if (bytes[i] == '\r') return i + 1 < len && bytes[i + 1] == '\n' ? 2 : 1;
    return 0;
}

SlString *sl_mail_crlf(const SlString *text) {
    Out o = {0};
    room_for(&o, (size_t)text->len + 2);
    const size_t len = (size_t)text->len;
    for (size_t i = 0; i < len;) {
        const size_t gap = line_break_at(text->bytes, len, i);
        if (gap) {
            put(&o, "\r\n", 2);
            i += gap;
        } else {
            put_byte(&o, text->bytes[i++]);
        }
    }
    return done(&o);
}

/* What a body can be sent as. Lines are counted as `sl_mail_crlf` would make them. */
int64_t sl_mail_kind(const SlString *text) {
    const size_t len = (size_t)text->len;
    bool eight = false;
    size_t line = 0;
    for (size_t i = 0; i < len;) {
        const size_t gap = line_break_at(text->bytes, len, i);
        if (gap) {
            line = 0;
            i += gap;
            continue;
        }
        const unsigned char c = (unsigned char)text->bytes[i++];
        if (c == 0) return SL_MAIL_ENCODE;
        if (c >= 0x80) eight = true;
        if (++line > 998) return SL_MAIL_ENCODE;
    }
    return eight ? SL_MAIL_8BIT : SL_MAIL_7BIT;
}

/* Lines of at most 76, with `=` at the end of each that's broken only to keep to that. A space or tab before a real line break is encoded, as a mail system may
 * drop it. */
SlString *sl_mail_quoted_printable(const SlString *text) {
    Out o = {0};
    room_for(&o, (size_t)text->len + (size_t)text->len / 8 + 8);
    const size_t len = (size_t)text->len;
    size_t line = 0;
    for (size_t i = 0; i < len;) {
        const size_t gap = line_break_at(text->bytes, len, i);
        if (gap) {
            put(&o, "\r\n", 2);
            line = 0;
            i += gap;
            continue;
        }
        const unsigned char c = (unsigned char)text->bytes[i++];
        const bool at_end = i == len || line_break_at(text->bytes, len, i) != 0;
        const bool plain = (c >= 33 && c <= 126 && c != '=') || ((c == ' ' || c == '\t') && !at_end);
        const size_t width = plain ? 1 : 3;
        /* The last character of a line may take the 76th place; anything else leaves room for the `=`. */
        if (line + width > (at_end ? 76 : 75)) {
            put(&o, "=\r\n", 3);
            line = 0;
        }
        if (plain) {
            put_byte(&o, (char)c);
        } else {
            const char escaped[3] = {'=', HEX[c >> 4], HEX[c & 15]};
            put(&o, escaped, 3);
        }
        line += width;
    }
    return done(&o);
}

/* How many bytes of a UTF-8 character start at `c`, or 1 for one that's broken. */
static size_t char_length(unsigned char c) {
    if (c >= 0xf0) return 4;
    if (c >= 0xe0) return 3;
    if (c >= 0xc0) return 2;
    return 1;
}

/* `=?UTF-8?B?...?=` words of at most 64 characters, so the first fits on a line after `Subject: `, with a space between each, where `sl_mail_fold` can break the line. Each word is whole characters, as RFC 2047
 * asks, and the space between two isn't part of the text. */
SlString *sl_mail_encoded_words(const SlString *text) {
    Out o = {0};
    const unsigned char *in = (const unsigned char *)text->bytes;
    const size_t len = (size_t)text->len;
    enum { MOST = 39 }; /* 52 characters of base64, and 12 around them */
    for (size_t i = 0; i < len;) {
        size_t take = 0;
        while (i + take < len) {
            const size_t next = char_length(in[i + take]);
            if (take + next > MOST && take > 0) break;
            take += next;
        }
        if (i + take > len) take = len - i;
        if (i > 0) put_byte(&o, ' ');
        put(&o, "=?UTF-8?B?", 10);
        put_base64(&o, in + i, take, false);
        put(&o, "?=", 2);
        i += take;
    }
    return done(&o);
}

/* A header line, `Name: value`, broken before a space or tab where it would pass 78 characters. A word longer than that stays whole, on a line of its own. */
SlString *sl_mail_fold(const SlString *header) {
    Out o = {0};
    room_for(&o, (size_t)header->len + 8);
    const char *in = header->bytes;
    const size_t len = (size_t)header->len;
    size_t start = 0; /* of the line being made, in `in` */
    while (len - start > 78) {
        size_t cut = 0;
        for (size_t i = start + 1; i <= start + 78 && i < len; i++) {
            if (in[i] == ' ' || in[i] == '\t') cut = i;
        }
        if (!cut) { /* the first word is longer than a line: break after it instead */
            for (size_t i = start + 1; i < len; i++) {
                if (in[i] == ' ' || in[i] == '\t') {
                    cut = i;
                    break;
                }
            }
        }
        if (!cut) break;
        put(&o, in + start, cut - start);
        put(&o, "\r\n", 2);
        start = cut;
    }
    put(&o, in + start, len - start);
    put(&o, "\r\n", 2);
    return done(&o);
}

/* A whole message, in `\r\n` lines, as DATA sends it: a `.` at the start of a line is doubled, and a line with only a `.` ends it. */
SlString *sl_mail_dot_stuff(const SlString *message) {
    Out o = {0};
    room_for(&o, (size_t)message->len + 64);
    const char *in = message->bytes;
    const size_t len = (size_t)message->len;
    bool line_start = true;
    for (size_t i = 0; i < len; i++) {
        if (line_start && in[i] == '.') put_byte(&o, '.');
        put_byte(&o, in[i]);
        line_start = in[i] == '\n';
    }
    if (!line_start) put(&o, "\r\n", 2);
    put(&o, ".\r\n", 3);
    return done(&o);
}

/* A parameter's value in a header, as `name="value"` if it's ASCII with no `"` or `\`, and as RFC 2231's `name*=utf-8''...` if not. */
SlString *sl_mail_parameter(const SlString *name, const SlString *value) {
    const unsigned char *v = (const unsigned char *)value->bytes;
    bool plain = true;
    for (int64_t i = 0; i < value->len && plain; i++) plain = v[i] < 128 && v[i] != '"' && v[i] != '\\';
    Out o = {0};
    put(&o, name->bytes, (size_t)name->len);
    if (plain) {
        put(&o, "=\"", 2);
        put(&o, value->bytes, (size_t)value->len);
        put_byte(&o, '"');
        return done(&o);
    }
    put(&o, "*=utf-8''", 9);
    for (int64_t i = 0; i < value->len; i++) {
        const unsigned char b = v[i];
        if ((b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || (b && strchr("!#$&+-.^_`|~", b))) {
            put_byte(&o, (char)b);
        } else {
            put_byte(&o, '%');
            put_byte(&o, HEX[b >> 4]);
            put_byte(&o, HEX[b & 15]);
        }
    }
    return done(&o);
}

/* RFC 5322's date, in UTC, as in `Thu, 5 Mar 2026 07:08:09 +0000`. Here rather than through `time`'s formatter, which would be most of what a program sending
 * mail carries. A `time.TestClock` holds it as it holds `Now`. */
SlString *sl_mail_date(void) {
    int64_t nanos = sl_clock_held();
    if (nanos == INT64_MIN) {
        struct timespec now;
        clock_gettime(CLOCK_REALTIME, &now);
        nanos = (int64_t)now.tv_sec * 1000000000 + now.tv_nsec;
    }
    time_t seconds = (time_t)(nanos / 1000000000 - (nanos % 1000000000 < 0));
    struct tm t;
    sl_zone_lock(); /* as libc's zone is behind it, see sloppy.h */
    gmtime_r(&seconds, &t);
    sl_zone_unlock();
    static const char DAYS[] = "SunMonTueWedThuFriSat", MONTHS[] = "JanFebMarAprMayJunJulAugSepOctNovDec";
    char out[48];
    int len = snprintf(out, sizeof out, "%.3s, %d %.3s %04d %02d:%02d:%02d +0000", DAYS + 3 * t.tm_wday, t.tm_mday, MONTHS + 3 * t.tm_mon, t.tm_year + 1900, t.tm_hour,
                       t.tm_min, t.tm_sec);
    return sl_string_copy(out, len);
}
