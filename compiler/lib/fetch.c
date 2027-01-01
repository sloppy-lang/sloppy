#include <arpa/inet.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/uio.h>
#include <unistd.h>

#include "fetch.h"
#include "sl_dial.h"
#include "sloppy.h"
#include "websocket.h"

#ifndef MSG_NOSIGNAL
#define MSG_NOSIGNAL 0 /* macOS doesn't have it, and gets SO_NOSIGPIPE on each socket */
#endif

#define INITIAL_BUFFER 4096
/* What's kept across all hosts, so a program going through many of them can't pile up descriptors. */
#define MAX_IDLE_TOTAL 128
#define MAX_CHUNK_LINE 4096
#define MAX_INTERIM 8
/* How many times a request that a server says it never looked at is sent again. */
#define MAX_RESENT 3
/* How much can go through one request without it parking, before other tasks get a turn. A fast server would otherwise hold them all up for as long as it had something to send. */
#define BURST_BYTES (256 * 1024)
/* The most TLS puts in one record. A request up to this goes in one, rather than a record each for its head and its body. */
#define TLS_RECORD 16384

/* RFC 9110's tchar: what a method or a header's name can be made of. */
static const unsigned char TCHAR[256] = {
    ['0' ... '9'] = 1, ['a' ... 'z'] = 1, ['A' ... 'Z'] = 1, ['!'] = 1, ['#'] = 1, ['$'] = 1, ['%'] = 1, ['&'] = 1, ['\''] = 1,
    ['*'] = 1, ['+'] = 1, ['-'] = 1, ['.'] = 1, ['^'] = 1, ['_'] = 1, ['`'] = 1, ['|'] = 1, ['~'] = 1,
};

static bool name_is(const char *name, size_t len, const char *want) {
    return strlen(want) == len && strncasecmp(name, want, len) == 0;
}

/* Whether a comma-separated header value contains this word. */
static bool has_token(const char *value, size_t len, const char *word) {
    size_t n = strlen(word), i = 0;
    while (i < len) {
        while (i < len && (value[i] == ' ' || value[i] == '\t' || value[i] == ',')) i++;
        size_t from = i;
        while (i < len && value[i] != ',') i++;
        size_t to = i;
        while (to > from && (value[to - 1] == ' ' || value[to - 1] == '\t')) to--;
        if (to - from == n && strncasecmp(value + from, word, n) == 0) return true;
    }
    return false;
}

static bool is_control(unsigned char ch) { return (ch < 0x20 && ch != '\t') || ch == 0x7f; }

/* What can be in a path or a query, past the letters and digits, from RFC 3986. `[` and `]` aren't, strictly, but they're in too many real queries to refuse. */
static bool url_char(unsigned char ch) {
    if (isalnum(ch)) return true;
    return ch != 0 && strchr("-._~!$&'()*+,;=:@/?[]%", ch) != NULL;
}

/*
 * Strict, since this decides where a request goes and what's sent there. Anything two readers of a URL could disagree about is refused rather than settled:
 * - credentials, which are also how `http://good.example@evil.example/` gets past a person reading it;
 * - a backslash;
 * - a host that's a number in some form C would take but the eye wouldn't;
 * - any character a request line can't have.
 * Nothing is encoded for the caller either, since that's how a line break gets through.
 */
const char *sl_fetch_parse_url(const char *u, size_t n, FetchUrl *o) {
    memset(o, 0, sizeof *o);
    for (size_t i = 0; i < n; i++) {
        if ((unsigned char)u[i] <= 0x20 || (unsigned char)u[i] >= 0x7f) return "a URL can't have spaces, line breaks or control characters in it, and anything else that isn't ASCII has to be percent-encoded";
    }
    size_t at;
    if (n >= 7 && strncasecmp(u, "http://", 7) == 0) {
        at = 7;
    } else if (n >= 8 && strncasecmp(u, "https://", 8) == 0) {
        o->https = true;
        at = 8;
    } else {
        return "a URL has to start with `http://` or `https://`";
    }
    size_t end = at;
    while (end < n && u[end] != '/' && u[end] != '?' && u[end] != '#') end++;
    o->authority_at = at;
    o->authority_len = end - at;
    if (memchr(u + at, '@', end - at)) return "a URL can't have a user or a password in it: send them in a header, as a `Redacted<string>`";

    size_t host_end;
    if (at < end && u[at] == '[') {
        const char *close = memchr(u + at, ']', end - at);
        if (!close) return "a URL's IPv6 address has to end with `]`";
        size_t len = (size_t)(close - (u + at)) - 1;
        if (len >= sizeof o->host) return "that IPv6 address is too long";
        memcpy(o->host, u + at + 1, len);
        struct in6_addr parsed;
        if (inet_pton(AF_INET6, o->host, &parsed) != 1) return "that isn't an IPv6 address";
        o->host_is_ip = true;
        host_end = at + len + 2;
    } else {
        host_end = at;
        while (host_end < end && u[host_end] != ':') host_end++;
        size_t len = host_end - at, label = 0;
        if (len == 0) return "a URL needs a host";
        if (len > 253) return "that host name is too long";
        size_t last = 0;
        for (size_t i = 0; i < len; i++) {
            unsigned char ch = (unsigned char)u[at + i];
            if (ch == '.') {
                if (label == 0) return "a host name can't have an empty part, or end with a dot";
                label = 0;
                last = i + 1;
            } else if (isalnum(ch) || ch == '-' || ch == '_') {
                if (++label > 63) return "a part of a host name can be 63 characters at most";
            } else {
                return "a host name can only have letters, digits, `-`, `_` and `.` in it, so one that isn't ASCII has to be written as `xn--` and a percent sign can't be used";
            }
            o->host[i] = (char)tolower(ch);
        }
        if (label == 0) return "a host name can't have an empty part, or end with a dot";
        /* Ending in a number means it's an address, and getaddrinfo reads `127.1`, `0x7f.1` and `2130706433` as one that nobody meant. */
        bool numeric = true;
        for (size_t i = last; i < len; i++) numeric = numeric && isdigit((unsigned char)o->host[i]);
        if (numeric || (len - last > 2 && o->host[last] == '0' && o->host[last + 1] == 'x')) {
            struct in_addr parsed;
            if (inet_pton(AF_INET, o->host, &parsed) != 1) return "a host that ends in a number has to be a whole IPv4 address, written in decimal";
            o->host_is_ip = true;
        }
    }

    o->port = o->https ? 443 : 80;
    if (host_end < end) {
        if (u[host_end] != ':') return "there's something after that IPv6 address that isn't a port";
        size_t digits = end - host_end - 1;
        if (digits == 0 || digits > 5) return "a port is a number from 1 to 65535";
        int port = 0;
        for (size_t i = host_end + 1; i < end; i++) {
            if (!isdigit((unsigned char)u[i])) return "a port is a number from 1 to 65535";
            port = port * 10 + (u[i] - '0');
        }
        if (port < 1 || port > 65535) return "a port is a number from 1 to 65535";
        o->port = port;
    }

    /* A `#` and what follows it are the client's, and never sent. */
    size_t target_end = end;
    while (target_end < n && u[target_end] != '#') target_end++;
    for (size_t i = end; i < n; i++) {
        if (i == target_end) continue;
        if (!url_char((unsigned char)u[i])) return "a URL's path and query can't have that character in them unless it's percent-encoded";
        if (u[i] == '%' && (i + 2 >= n || !isxdigit((unsigned char)u[i + 1]) || !isxdigit((unsigned char)u[i + 2]))) return "a `%` in a URL has to be followed by two hex digits";
    }
    o->target_at = end;
    o->target_len = target_end - end;
    o->target_needs_slash = end == target_end || u[end] != '/';
    return NULL;
}

int64_t sl_fetch_scan_head(const char *data, size_t len, size_t *from) {
    size_t i = *from;
    for (;;) {
        const char *newline = i < len ? memchr(data + i, '\n', len - i) : NULL;
        if (!newline) {
            *from = i;
            return 0;
        }
        size_t at = (size_t)(newline - data);
        /* A bare LF is one way for two readers to disagree about where a response ends. */
        if (at == i || data[at - 1] != '\r') return -1;
        if (at == i + 1) return (int64_t)at + 1;
        i = at + 1;
    }
}

/* Where the line from `at` ends, at its CRLF, or `len` if it doesn't, as http.c finds it. */
static size_t line_end_at(const char *d, size_t at, size_t len) {
    for (;;) {
        const char *const cr = at < len ? memchr(d + at, '\r', len - at) : NULL;
        if (!cr) return len;
        const size_t i = (size_t)(cr - d);
        if (i + 1 >= len || d[i + 1] == '\n') return i;
        at = i + 1;
    }
}

const char *sl_fetch_parse_head(const char *d, size_t len, FetchHead *h) {
    memset(h, 0, sizeof *h);
    const size_t line_end = line_end_at(d, 0, len);
    if (line_end + 1 >= len) return "its head has no end";

    /* HTTP/1.x SP status [SP reason] */
    if (line_end < 12 || memcmp(d, "HTTP/1.", 7) != 0 || (d[7] != '0' && d[7] != '1') || d[8] != ' ') return "its status line isn't one for HTTP/1.0 or HTTP/1.1";
    const bool http10 = d[7] == '0';
    h->http10 = http10;
    if (d[9] < '1' || d[9] > '9' || d[10] < '0' || d[10] > '9' || d[11] < '0' || d[11] > '9') return "its status isn't a number from 100 to 999";
    h->status = (d[9] - '0') * 100 + (d[10] - '0') * 10 + (d[11] - '0');
    if (line_end > 12 && d[12] != ' ') return "its status isn't a number from 100 to 999";
    if (sl_field_unsafe_at((const unsigned char *)d + 12, (const unsigned char *)d + line_end) != (const unsigned char *)d + line_end) return "its status line has a control character in it";

    bool close = false, keep = false, encoded = false;
    int count = 0;
    h->lines_at = line_end + 2;
    size_t at = h->lines_at;
    for (;;) {
        if (at + 1 >= len) return "its head has no end";
        if (d[at] == '\r' && d[at + 1] == '\n') break;
        if (++count > FETCH_MAX_HEADERS) return "it has more than 256 header lines, which is more than this client takes";
        const size_t end = line_end_at(d, at, len);
        if (end + 1 >= len) return "its head has no end";

        /* A line starting with whitespace, the old way of continuing the last, falls out here too, since whitespace isn't a tchar. */
        size_t colon = at;
        while (colon < end && TCHAR[(unsigned char)d[colon]]) colon++;
        if (colon == at || colon >= end || d[colon] != ':') return "it has a header line that isn't a name, a colon and a value";
        size_t name_len = colon - at, from = colon + 1, to = end;
        while (from < to && (d[from] == ' ' || d[from] == '\t')) from++;
        while (to > from && (d[to - 1] == ' ' || d[to - 1] == '\t')) to--;
        if (sl_field_unsafe_at((const unsigned char *)d + from, (const unsigned char *)d + to) != (const unsigned char *)d + to) return "a header has a control character in it";
        const char *name = d + at, *value = d + from;
        size_t value_len = to - from;

        if (name_is(name, name_len, "content-length")) {
            if (value_len == 0 || value_len > 18) return "its `Content-Length` isn't a number that makes sense";
            int64_t parsed = 0;
            for (size_t v = 0; v < value_len; v++) {
                if (value[v] < '0' || value[v] > '9') return "its `Content-Length` isn't a number that makes sense";
                parsed = parsed * 10 + (value[v] - '0');
            }
            /* Two different lengths are the classic way to get one response read as two. */
            if (h->has_length && parsed != h->content_length) return "it has two different values for `Content-Length`";
            h->has_length = true;
            h->content_length = parsed;
        } else if (name_is(name, name_len, "transfer-encoding")) {
            if (encoded || !name_is(value, value_len, "chunked")) return "it has a `Transfer-Encoding` other than one `chunked`";
            encoded = true;
        } else if (name_is(name, name_len, "connection")) {
            close = close || has_token(value, value_len, "close");
            keep = keep || has_token(value, value_len, "keep-alive");
        }
        at = end + 2;
    }
    if (encoded && h->has_length) return "it has both `Content-Length` and `Transfer-Encoding`";
    if (encoded && http10) return "HTTP/1.0 has no `Transfer-Encoding`";
    h->chunked = encoded;
    h->lines_len = at - h->lines_at;
    h->keep_alive = !close && (!http10 || keep);
    return NULL;
}

enum { CHUNK_SIZE, CHUNK_EXTENSION, CHUNK_SIZE_LF, CHUNK_DATA, CHUNK_DATA_CR, CHUNK_DATA_LF, CHUNK_TRAILER, CHUNK_TRAILER_NAME, CHUNK_TRAILER_VALUE, CHUNK_TRAILER_LF, CHUNK_END_LF };
/* Where in `;name=value` an extension is, a byte at a time, as http.c's `chunk_ext_ok` reads it all at once: a name and a value that are tokens, or a quoted
 * string for the value, and no spaces around the `;` and `=`. */
enum { EXT_NAME_START, EXT_NAME, EXT_VALUE_START, EXT_TOKEN, EXT_QUOTED, EXT_ESCAPED, EXT_QUOTE_ENDED };
/* Framing a body can have beyond what its data allows for, as http.c has it: 16 bytes for each chunk and two for each byte in it. Extensions are what it
 * bounds, as a server could otherwise send 4 KiB of them for each byte of the body, which `maxBody` would let through as a body of a few bytes. */
#define CHUNK_EXCESS_MOST 16384

static int hex_value(unsigned char ch) {
    if (ch >= '0' && ch <= '9') return ch - '0';
    if (ch >= 'a' && ch <= 'f') return ch - 'a' + 10;
    if (ch >= 'A' && ch <= 'F') return ch - 'A' + 10;
    return -1;
}

static const char TRAILERS_TOO_LONG[] = "its trailers are longer than the limit on a head";
static const char BAD_EXTENSION[] = "a chunk has an extension that isn't `;name` or `;name=value`";

/* One more byte of an extension, and whether it can be part of one. */
static bool extension_step(FetchChunks *s, unsigned char ch) {
    switch (s->ext) {
    case EXT_NAME_START:
        s->ext = EXT_NAME;
        return TCHAR[ch];
    case EXT_NAME:
    case EXT_TOKEN:
        if (ch == ';') {
            s->ext = EXT_NAME_START;
        } else if (ch == '=' && s->ext == EXT_NAME) {
            s->ext = EXT_VALUE_START;
        } else {
            return TCHAR[ch];
        }
        return true;
    case EXT_VALUE_START:
        s->ext = ch == '"' ? EXT_QUOTED : EXT_TOKEN;
        return ch == '"' || TCHAR[ch];
    case EXT_QUOTED:
        if (ch == '"') s->ext = EXT_QUOTE_ENDED;
        if (ch == '\\') s->ext = EXT_ESCAPED;
        return !is_control(ch);
    case EXT_ESCAPED:
        s->ext = EXT_QUOTED;
        return !is_control(ch);
    default: /* after a quoted string, which only another extension can follow */
        s->ext = EXT_NAME_START;
        return ch == ';';
    }
}

const char *sl_fetch_chunks(FetchChunks *s, const char *d, size_t len, size_t max_trailers, size_t *used, const char **body, size_t *body_len) {
    *body = NULL;
    *body_len = 0;
    s->tail = NULL;
    s->tail_len = 0;
    size_t i = 0;
    while (i < len && !s->done) {
        const unsigned char ch = (unsigned char)d[i];
        if (s->state >= CHUNK_TRAILER) {
            if (++s->trailers > max_trailers) return TRAILERS_TOO_LONG;
            /* All but the blank line that ends them, which is the only CR a line starts with. */
            if (s->state != CHUNK_END_LF && (s->state != CHUNK_TRAILER || ch != '\r')) {
                if (!s->tail) s->tail = d + i;
                s->tail_len++;
            }
        }
        switch (s->state) {
        case CHUNK_SIZE:
        case CHUNK_EXTENSION:
            if (++s->line > MAX_CHUNK_LINE) return "the line before a chunk is too long";
            if (ch == '\r') {
                if (s->digits == 0) return "a chunk's size isn't a hex number";
                if (s->state == CHUNK_EXTENSION && s->ext != EXT_NAME && s->ext != EXT_TOKEN && s->ext != EXT_QUOTE_ENDED) return BAD_EXTENSION;
                s->state = CHUNK_SIZE_LF;
            } else if (s->state == CHUNK_EXTENSION) {
                if (!extension_step(s, ch)) return BAD_EXTENSION;
            } else if (ch == ';' && s->digits > 0) {
                s->state = CHUNK_EXTENSION;
                s->ext = EXT_NAME_START;
            } else {
                const int digit = hex_value(ch);
                if (digit < 0) return "a chunk's size isn't a hex number";
                /* 1 to 16 digits, leading zeros and all, as http.c takes them, so a size can't wrap around into something small. */
                if (s->digits == 16) return "a chunk's size has more than 16 hex digits";
                s->size = s->size * 16 + (uint64_t)digit;
                s->digits++;
            }
            i++;
            break;
        case CHUNK_SIZE_LF: {
            if (ch != '\n') return "the line before a chunk doesn't end in CRLF";
            i++;
            /* What's over 16 bytes and twice the size, if anything is, counting the line with its CRLF and the CRLF after the data, as http.c does. Taking the size
             * away twice, each time only from more than it, keeps a huge size from wrapping, where doubling it could. */
            const uint64_t excess = s->excess + s->line + 1 + 2;
            s->excess = excess > 16 && excess - 16 > s->size && excess - 16 - s->size > s->size ? excess - 16 - 2 * s->size : 0;
            if (s->excess > CHUNK_EXCESS_MOST) return "its chunks have far more framing than data, as extensions on chunks of a few bytes do";
            s->state = s->size == 0 ? CHUNK_TRAILER : CHUNK_DATA;
            break;
        }
        case CHUNK_DATA: {
            const size_t here = len - i < s->size ? len - i : (size_t)s->size;
            *body = d + i;
            *body_len = here;
            s->size -= here;
            if (s->size == 0) s->state = CHUNK_DATA_CR;
            *used = i + here;
            return NULL;
        }
        case CHUNK_DATA_CR:
            if (ch != '\r') return "a chunk is longer than it said";
            s->state = CHUNK_DATA_LF;
            i++;
            break;
        case CHUNK_DATA_LF:
            if (ch != '\n') return "a chunk doesn't end in CRLF";
            s->state = CHUNK_SIZE;
            s->line = s->digits = 0;
            i++;
            break;
        case CHUNK_TRAILER:
            if (ch == '\r') {
                s->state = CHUNK_END_LF;
            } else if (TCHAR[ch]) {
                s->state = CHUNK_TRAILER_NAME;
            } else {
                return "a trailer isn't a name, a colon and a value";
            }
            i++;
            break;
        case CHUNK_TRAILER_NAME:
            if (ch == ':') {
                s->state = CHUNK_TRAILER_VALUE;
            } else if (!TCHAR[ch]) {
                return "a trailer isn't a name, a colon and a value";
            }
            i++;
            break;
        case CHUNK_TRAILER_VALUE:
            if (ch == '\r') {
                s->state = CHUNK_TRAILER_LF;
            } else if (is_control(ch)) {
                return "a trailer has a control character in it";
            }
            i++;
            break;
        case CHUNK_TRAILER_LF:
            if (ch != '\n') return "a trailer doesn't end in CRLF";
            s->state = CHUNK_TRAILER;
            i++;
            break;
        case CHUNK_END_LF:
            if (ch != '\n') return "a chunked body doesn't end in CRLF";
            s->done = true;
            i++;
            break;
        }
    }
    *used = i;
    return NULL;
}

/* Finds the index-th line of a head's header lines. */
static bool nth_header(SlString *head, int64_t index, const char **name, size_t *name_len, const char **value, size_t *value_len) {
    const char *at = head->bytes, *end = at + head->len;
    for (int64_t i = 0; at < end; i++) {
        const char *line_end = memchr(at, '\r', (size_t)(end - at));
        if (!line_end) return false;
        if (i == index) {
            const char *colon = memchr(at, ':', (size_t)(line_end - at));
            if (!colon) return false;
            const char *from = colon + 1, *to = line_end;
            while (from < to && (*from == ' ' || *from == '\t')) from++;
            while (to > from && (to[-1] == ' ' || to[-1] == '\t')) to--;
            *name = at;
            *name_len = (size_t)(colon - at);
            *value = from;
            *value_len = (size_t)(to - from);
            return true;
        }
        at = line_end + 2;
    }
    return false;
}

SlString *sl_fetch_header(SlString *head, SlString *name) {
    const char *key, *value;
    size_t key_len, value_len;
    for (int64_t i = 0; nth_header(head, i, &key, &key_len, &value, &value_len); i++) {
        if ((int64_t)key_len == name->len && strncasecmp(key, name->bytes, key_len) == 0) return sl_string_copy(value, (int64_t)value_len);
    }
    return NULL;
}

SlString *sl_fetch_header_name(SlString *head, int64_t index) {
    const char *key, *value;
    size_t key_len, value_len;
    if (!nth_header(head, index, &key, &key_len, &value, &value_len)) return NULL;
    return sl_string_copy(key, (int64_t)key_len);
}

SlString *sl_fetch_header_value(SlString *head, int64_t index) {
    const char *key, *value;
    size_t key_len, value_len;
    if (!nth_header(head, index, &key, &key_len, &value, &value_len)) return NULL;
    return sl_string_copy(value, (int64_t)value_len);
}

const FetchTlsOps *sl_fetch_tls_ops;
const FetchH2Ops *sl_fetch_h2_ops;

enum { STREAM_NONE, STREAM_LENGTH, STREAM_CHUNKS, STREAM_CLOSE };

void sl_fetch_say(FetchCall *c, int64_t kind, const char *why) {
    c->kind = kind;
    snprintf(c->why, sizeof c->why, "%s", why);
}
#define say sl_fetch_say

FetchCall *sl_fetch_new(SlString *method, SlString *url) {
    FetchCall *c = calloc(1, sizeof *c);
    if (!c) abort();
    c->started = sl_now_ns();
    c->url = malloc((size_t)url->len + 1);
    c->method = malloc((size_t)method->len + 1);
    if (!c->url || !c->method) abort();
    memcpy(c->url, url->bytes, (size_t)url->len);
    c->url[url->len] = 0;
    c->url_len = (size_t)url->len;
    memcpy(c->method, method->bytes, (size_t)method->len);
    c->method[method->len] = 0;
    c->method_len = (size_t)method->len;
    const char *wrong = sl_fetch_parse_url(c->url, c->url_len, &c->parsed);
    if (wrong) say(c, FETCH_BAD_REQUEST, wrong);

    /* CONNECT has an answer of another kind altogether. */
    bool good = method->len > 0 && !name_is(c->method, c->method_len, "CONNECT");
    for (int64_t i = 0; good && i < method->len; i++) good = TCHAR[(unsigned char)method->bytes[i]];
    if (!good && !wrong) say(c, FETCH_BAD_REQUEST, "a method is one word of letters, and can't be CONNECT");
    c->is_head = strcmp(c->method, "HEAD") == 0;
    /* RFC 9110's idempotent methods, which are the only ones that can safely be sent twice. */
    c->idempotent = c->is_head || strcmp(c->method, "GET") == 0 || strcmp(c->method, "PUT") == 0 || strcmp(c->method, "DELETE") == 0 || strcmp(c->method, "OPTIONS") == 0 || strcmp(c->method, "TRACE") == 0;
    c->wants_length = strcmp(c->method, "POST") == 0 || strcmp(c->method, "PUT") == 0 || strcmp(c->method, "PATCH") == 0;
    return c;
}

static void conn_close(FetchConn *conn);

const FetchFileOps *sl_fetch_file_ops;

/* Inline, so a program that never sends a body alongside its answer has it once, in `sl_fetch_free`, as it did before. */
static inline __attribute__((always_inline)) void call_free(FetchCall *c);

/* The answer's side letting go while what makes the body still holds the request: its stream is reset and whatever makes the body is stopped, and the
 * sending side frees the request when it lets go too. */
static void orphaned(FetchCall *c) {
    c->orphaned = true;
    if (!c->kind) say(c, FETCH_CLOSED, "nothing is reading the answer any more");
    if (c->stream) sl_fetch_h2_ops->stop(c);
    if (c->stop_sending) sl_cancel_cancel(c->stop_sending);
}

/* Set by `sl_fetch_sender`, so a program that never makes a body in pieces has none of `orphaned`. Every thread sets it to the same thing, and only one that
 * has set it can have a request with a hold on it. */
static void (*_Atomic on_orphan)(FetchCall *c);

void sl_fetch_free(FetchCall *c) {
    if (c->holds) {
        atomic_load_explicit(&on_orphan, memory_order_relaxed)(c);
        return;
    }
    call_free(c);
}

int64_t sl_fetch_sender(FetchCall *c) {
    atomic_store_explicit(&on_orphan, orphaned, memory_order_relaxed);
    c->holds++;
    return (int64_t)(intptr_t)c;
}

void sl_fetch_sending_free(int64_t sending) {
    FetchCall *c = (FetchCall *)(intptr_t)sending;
    if (--c->holds == 0 && c->orphaned) call_free(c);
}

void sl_fetch_stop_sending_with(FetchCall *c, int64_t held_cancel) {
    sl_release((SlObj *)c->stop_sending);
    c->stop_sending = (SlCancel *)(intptr_t)held_cancel;
}

static inline __attribute__((always_inline)) void call_free(FetchCall *c) {
    if (c->files) sl_fetch_file_ops->done(c);
    sl_fetch_ws_free((int64_t)(intptr_t)c->socket);
    if (c->stream) sl_fetch_h2_ops->abandon(c);
    sl_release((SlObj *)c->waiter.wake);
    sl_release((SlObj *)c->sender.wake);
    sl_release((SlObj *)c->stop_sending);
    if (c->open) conn_close(c->open);
    /* A body that was still going up: the server has part of a request, so the connection is no use to anyone. */
    if (c->up) conn_close(c->up);
    sl_release(c->held);
    sl_release(c->head_text);
    free(c->url);
    free(c->method);
    free(c->lines);
    free(c->request);
    free(c->body);
    free(c->trailers);
    free(c->file_piece);
    free(c->panicked);
    free(c);
}

static void append_line(FetchCall *c, const char *name, size_t name_len, const char *value, size_t value_len) {
    const size_t need = c->lines_len + name_len + value_len + 5;
    if (need > c->lines_cap) {
        c->lines_cap = need * 2;
        c->lines = realloc(c->lines, c->lines_cap);
        if (!c->lines) abort();
    }
    char *to = c->lines + c->lines_len;
    memcpy(to, name, name_len);
    to += name_len;
    memcpy(to, ": ", 2);
    to += 2;
    memcpy(to, value, value_len);
    to += value_len;
    memcpy(to, "\r\n", 2);
    c->lines_len += name_len + value_len + 4;
}

static bool has_line(const FetchCall *c, const char *name, size_t name_len) {
    const char *at = c->lines, *end = at + c->lines_len;
    while (at < end) {
        if ((size_t)(end - at) > name_len && at[name_len] == ':' && strncasecmp(at, name, name_len) == 0) return true;
        at = memchr(at, '\n', (size_t)(end - at)) + 1;
    }
    return false;
}

/* A header built from what someone else sent mustn't be able to add another header, or a whole request. How a message is framed or carried is this client's to say, since a
 * conflict there is how one request gets taken for two. An error never quotes the value, which may be a secret. */
void sl_fetch_add_header(FetchCall *c, SlString *name, SlString *value, bool if_absent) {
    if (c->kind) return;
    const char *n = name->bytes;
    const size_t len = (size_t)name->len;
    bool good = len > 0;
    for (size_t i = 0; good && i < len; i++) good = TCHAR[(unsigned char)n[i]];
    if (!good) {
        say(c, FETCH_BAD_REQUEST, "a header's name is one word, with no spaces, line breaks or control characters");
        return;
    }
    for (int64_t i = 0; i < value->len; i++) {
        if (is_control((unsigned char)value->bytes[i])) {
            snprintf(c->why, sizeof c->why, "the header `%.64s` has a line break or control character in its value", n);
            c->kind = FETCH_BAD_REQUEST;
            return;
        }
    }
    /* `TE: trailers` only says the caller reads trailers, and is the one `TE` HTTP/2 allows: gRPC's servers want it, to tell a proxy that drops them. */
    const bool te_trailers = name_is(n, len, "te") && name_is(value->bytes, (size_t)value->len, "trailers");
    static const char *const OURS[] = {"content-length", "transfer-encoding", "connection", "upgrade", "te", "trailer", "keep-alive", "proxy-connection"};
    for (size_t i = 0; i < sizeof OURS / sizeof *OURS && !te_trailers; i++) {
        if (name_is(n, len, OURS[i])) {
            snprintf(c->why, sizeof c->why, "the header `%.64s` is what this client says for itself", n);
            c->kind = FETCH_BAD_REQUEST;
            return;
        }
    }
    const bool is_host = name_is(n, len, "host");
    if (has_line(c, n, len)) {
        if (if_absent) return;
        if (is_host) {
            say(c, FETCH_BAD_REQUEST, "a request can only have one `Host`");
            return;
        }
    }
    if (is_host) c->has_host = true;
    append_line(c, n, len, value->bytes, (size_t)value->len);
}

/* Written once, since a retry says the same thing. A `body_len` under zero is a body whose length isn't known, which goes in chunks. */
static void build_request(FetchCall *c, int64_t body_len) {
    const FetchUrl *u = &c->parsed;
    if (!has_line(c, "User-Agent", 10)) append_line(c, "User-Agent", 10, "sloppy", 6);
    if (!has_line(c, "Accept", 6)) append_line(c, "Accept", 6, "*/*", 3);
    const size_t room = c->method_len + u->target_len + u->authority_len + c->lines_len + 128;
    char *out = malloc(room);
    if (!out) abort();
    size_t n = (size_t)snprintf(out, room, "%s %s%.*s HTTP/1.1\r\n", c->method, u->target_needs_slash ? "/" : "", (int)u->target_len, c->url + u->target_at);
    if (!c->has_host) n += (size_t)snprintf(out + n, room - n, "Host: %.*s\r\n", (int)u->authority_len, c->url + u->authority_at);
    if (c->lines_len) memcpy(out + n, c->lines, c->lines_len);
    n += c->lines_len;
    if (body_len < 0) {
        n += (size_t)snprintf(out + n, room - n, "Transfer-Encoding: chunked\r\n");
    } else if (body_len > 0 || c->wants_length) {
        n += (size_t)snprintf(out + n, room - n, "Content-Length: %lld\r\n", (long long)body_len);
    }
    if (c->max_idle <= 0) n += (size_t)snprintf(out + n, room - n, "Connection: close\r\n");
    memcpy(out + n, "\r\n", 2);
    c->request = out;
    c->request_len = n + 2;
}

static void conn_free(FetchConn *conn) {
    free(conn->host);
    free(conn->buf);
    free(conn);
}

void sl_fetch_conn_destroy(FetchConn *conn) {
    if (conn->tls) {
        sl_fetch_tls_ops->finish(conn->tls);
        sl_fetch_tls_ops->close(conn->tls);
    }
    sl_fd_forget(conn->fd);
    sl_io_close(conn->fd);
    conn_free(conn);
}

/* An HTTP/2 connection can still have streams their requests haven't released, so the HTTP/2 side says when it's really over. */
static void conn_close(FetchConn *conn) {
    if (conn->h2) {
        sl_fetch_h2_ops->release(conn, true);
    } else {
        sl_fetch_conn_destroy(conn);
    }
}

/* What's kept for later, most recent first, so a small burst keeps using the same few. It's one short list, so walking it costs nothing next to the
 * system calls every request makes. */
static _Thread_local struct {
    FetchConn *first, *last;
    int count;
    pid_t pid;
    uint64_t closings;
} idle; /* each thread's, as a connection waits on the reactor of the thread that opened it */

static void idle_unlink(FetchConn *conn) {
    if (conn->prev) {
        conn->prev->next = conn->next;
    } else {
        idle.first = conn->next;
    }
    if (conn->next) {
        conn->next->prev = conn->prev;
    } else {
        idle.last = conn->prev;
    }
    idle.count--;
}

/* After a fork, this process has copies of its parent's connections, which sl_tasks_after_fork closed. All that's left is to forget them, using
 * neither their numbers nor what they have to say: the numbers are, or will be, in use by something else, and the session's end isn't this process's to say. */
static void idle_after_fork(void) {
    const pid_t now = getpid();
    if (idle.pid == now) return;
    idle.pid = now;
    for (FetchConn *conn = idle.first, *next; conn; conn = next) {
        next = conn->next;
        if (conn->h2) {
            sl_fetch_h2_ops->release(conn, false);
            continue;
        }
        if (conn->tls) sl_fetch_tls_ops->close(conn->tls);
        conn_free(conn);
    }
    idle.first = idle.last = NULL;
    idle.count = 0;
}

static bool same_place(const FetchConn *conn, const char *host, int port, int64_t tls_config) {
    return conn->port == port && conn->tls_config == tls_config && strcmp(conn->host, host) == 0;
}

/* Whether a connection that's been waiting has heard nothing since. It may have been told it's over, or be saying something nobody asked for; either way it's no use. */
static bool still_quiet(FetchConn *conn) {
    if (conn->h2) return sl_fetch_h2_ops->usable(conn);
    if (conn->tls) return sl_fetch_tls_ops->idle(conn->tls) == FETCH_IDLE_QUIET;
    char one;
    const ssize_t got = sl_io_peek(conn->fd, &one, 1);
    return got < 0 && errno == EAGAIN;
}

static void idle_close_all(void) {
    while (idle.first) {
        FetchConn *conn = idle.first;
        idle_unlink(conn);
        conn_close(conn);
    }
}

/* How many times `closeIdle` has been asked for, anywhere. A connection has to be closed by the thread that has it, so each thread does that the next time it's about to use one. */
static _Atomic uint64_t idle_closings;

static FetchConn *idle_take(const FetchCall *c, int64_t tls_config) {
    idle_after_fork();
    const uint64_t closings = atomic_load(&idle_closings);
    if (idle.closings != closings) {
        idle.closings = closings;
        idle_close_all();
    }
    const uint64_t now = sl_now_ns();
    for (FetchConn *conn = idle.first, *next; conn; conn = next) {
        next = conn->next;
        if (conn->idle_until <= now) {
            idle_unlink(conn);
            conn_close(conn);
        } else if (same_place(conn, c->parsed.host, c->parsed.port, tls_config) && (conn->h2 ? c->h2_ok : !c->h2_ok || conn->tls)) { /* HTTP/1.1 without TLS isn't what prior knowledge asked for */
            idle_unlink(conn);
            if (still_quiet(conn)) {
                /* That looked, and found nothing waiting, so the answer to what's written next is waited for before it's read. */
                if (!conn->h2) conn->must_wait = true;
                return conn;
            }
            conn_close(conn);
        }
    }
    return NULL;
}

void sl_fetch_idle_put(FetchConn *conn, const FetchCall *c) {
    int same = 0;
    for (FetchConn *other = idle.first; other; other = other->next) same += same_place(other, conn->host, conn->port, conn->tls_config);
    if (same >= c->max_idle) {
        conn_close(conn);
        return;
    }
    if (idle.count >= MAX_IDLE_TOTAL) {
        FetchConn *oldest = idle.last;
        idle_unlink(oldest);
        conn_close(oldest);
    }
    /* Over HTTP/1.1 nothing should be there, and whatever is has been looked at. Over HTTP/2 it can be the start of a frame that's nothing to do with any request, such as a
     * PING, and losing it would lose the place in everything that follows. */
    if (!conn->h2) conn->pos = conn->len = 0;
    conn->idle_until = sl_deadline_ms(c->idle_ms);
    conn->prev = NULL;
    conn->next = idle.first;
    if (idle.first) {
        idle.first->prev = conn;
    } else {
        idle.last = conn;
    }
    idle.first = conn;
    idle.count++;
}

void sl_fetch_close_idle(void) {
    idle_after_fork();
    idle.closings = atomic_fetch_add(&idle_closings, 1) + 1;
    idle_close_all();
}

/* What's written in a URL needs no looking up, or a thread. Zero if it can't be read as an address, which the parser has made sure of. */
static socklen_t literal_address(const FetchUrl *u, struct sockaddr_storage *out) {
    memset(out, 0, sizeof *out);
    struct sockaddr_in *v4 = (struct sockaddr_in *)out;
    if (inet_pton(AF_INET, u->host, &v4->sin_addr) == 1) {
        v4->sin_family = AF_INET;
        v4->sin_port = htons((uint16_t)u->port);
        return sizeof *v4;
    }
    struct sockaddr_in6 *v6 = (struct sockaddr_in6 *)out;
    if (inet_pton(AF_INET6, u->host, &v6->sin6_addr) == 1) {
        v6->sin6_family = AF_INET6;
        v6->sin6_port = htons((uint16_t)u->port);
        return sizeof *v6;
    }
    return 0;
}

static int connect_any(FetchCall *c) {
    struct sockaddr_storage literal;
    const socklen_t literal_size = literal_address(&c->parsed, &literal);
    struct addrinfo single = {.ai_addr = (struct sockaddr *)&literal, .ai_addrlen = literal_size};
    struct addrinfo *found = NULL;
    if (!literal_size) {
        SlFdWait waited;
        int wrong;
        found = sl_dial_lookup(c->parsed.host, c->parsed.port, SOCK_STREAM, false, c->connect_by, &waited, &wrong);
        if (waited == SL_FD_TIMEOUT) say(c, FETCH_TIMEOUT_CONNECT, "");
        if (!found && waited == SL_FD_READY) say(c, wrong ? FETCH_DNS : FETCH_UNREACHABLE, wrong ? gai_strerror(wrong) : "there are no descriptors or memory left to look up a name with");
        if (!found) return -1;
    }
    int error;
    const int fd = sl_dial(found ? found : &single, c->connect_by, &error);
    if (found) freeaddrinfo(found);
    if (fd >= 0 || sl_unwinding) return fd;
    if (error == ETIMEDOUT) {
        say(c, FETCH_TIMEOUT_CONNECT, "");
    } else if (error == ECONNREFUSED) {
        say(c, FETCH_REFUSED, "");
    } else {
        say(c, FETCH_UNREACHABLE, strerror(error));
    }
    return -1;
}

/* All of a handshake counts as connecting, since nothing has been asked yet. */
static bool tls_handshake(FetchCall *c, FetchConn *conn) {
    for (;;) {
        const FetchTlsIo done = sl_fetch_tls_ops->handshake(conn->tls, c->why, sizeof c->why);
        if (done == FETCH_TLS_DONE) return true;
        if (done != FETCH_TLS_WANT_READ && done != FETCH_TLS_WANT_WRITE) {
            c->kind = FETCH_TLS;
            return false;
        }
        const SlFdWait waited = sl_fd_wait(conn->fd, done == FETCH_TLS_WANT_WRITE, c->connect_by);
        if (waited == SL_FD_TIMEOUT) say(c, FETCH_TIMEOUT_CONNECT, "");
        if (waited != SL_FD_READY) return false;
    }
}

static FetchConn *open_connection(FetchCall *c, int64_t tls_config, bool offer_h2) {
    if (tls_config) {
        SlFdWait waited = SL_FD_READY;
        if (!sl_fetch_tls_ops->ready(tls_config, c->connect_by, c->why, sizeof c->why, &waited)) {
            if (waited == SL_FD_TIMEOUT) {
                say(c, FETCH_TIMEOUT_CONNECT, "");
            } else if (waited == SL_FD_READY) {
                c->kind = FETCH_TLS;
            }
            return NULL;
        }
    }
    const int fd = connect_any(c);
    if (fd < 0) return NULL;
    FetchConn *conn = calloc(1, sizeof *conn);
    char *buf = conn ? malloc(INITIAL_BUFFER) : NULL;
    char *host = buf ? strdup(c->parsed.host) : NULL;
    if (!host) abort();
    conn->fd = fd;
    conn->host = host;
    conn->port = c->parsed.port;
    conn->tls_config = tls_config;
    conn->buf = buf;
    conn->cap = INITIAL_BUFFER;
    conn->must_wait = true;
    if (tls_config) {
        conn->tls = sl_fetch_tls_ops->open(tls_config, fd, c->parsed.host, c->parsed.host_is_ip, offer_h2, c->why, sizeof c->why);
        if (!conn->tls) c->kind = FETCH_TLS;
        if (!conn->tls || !tls_handshake(c, conn)) {
            conn_close(conn);
            return NULL;
        }
        conn->must_wait = false; /* it may have read something along with the end of the handshake */
    }
    return conn;
}

/* Gives other tasks a turn when this one hasn't parked for a while. */
static bool take_turns(FetchCall *c, size_t moved) {
    c->burst += moved;
    if (c->burst < BURST_BYTES) return true;
    c->burst = 0;
    sl_yield();
    return !sl_unwinding;
}

/* What's there, up to `room`, parking until something is. */
static Moved read_some(FetchCall *c, FetchConn *conn, char *into, size_t room, size_t *got) {
    for (;;) {
        /* What keeps finding something to read never parks, so nothing else would hold it to its limit. */
        if (sl_now_ns() >= c->finish_by) return MOVED_TIMEOUT;
        if (conn->must_wait) {
            c->burst = 0;
            const SlFdWait waited = sl_fd_wait(conn->fd, false, c->finish_by);
            if (waited == SL_FD_TIMEOUT) return MOVED_TIMEOUT;
            if (waited == SL_FD_CANCELLED) return MOVED_CANCELLED;
            conn->must_wait = false;
        }
        if (conn->tls) {
            bool empty = false;
            switch (sl_fetch_tls_ops->read(conn->tls, into, room, got, &empty, c->why, sizeof c->why)) {
            case FETCH_TLS_DONE:
                conn->must_wait = empty;
                return take_turns(c, *got) ? MOVED_DATA : MOVED_CANCELLED;
            case FETCH_TLS_WANT_READ:
                conn->must_wait = true;
                break;
            case FETCH_TLS_WANT_WRITE: {
                const SlFdWait waited = sl_fd_wait(conn->fd, true, c->finish_by);
                if (waited == SL_FD_TIMEOUT) return MOVED_TIMEOUT;
                if (waited == SL_FD_CANCELLED) return MOVED_CANCELLED;
                break;
            }
            case FETCH_TLS_EOF: return MOVED_EOF;
            case FETCH_TLS_CUT_SHORT: return MOVED_CUT_SHORT;
            case FETCH_TLS_FAILED: return MOVED_TLS;
            }
            continue;
        }
        const ssize_t read_now = sl_io_read(conn->fd, into, room);
        if (read_now > 0) {
            *got = (size_t)read_now;
            /* Edge-triggered: a short read means the socket is empty, and new data will raise a new edge. */
            conn->must_wait = (size_t)read_now < room;
            return take_turns(c, *got) ? MOVED_DATA : MOVED_CANCELLED;
        }
        if (read_now == 0) return MOVED_EOF;
        if (errno == EAGAIN) {
            conn->must_wait = true;
        } else if (errno != EINTR) {
            return MOVED_GONE;
        }
    }
}

/* Room for at least `want` more in the connection's buffer, with what's been taken from the front of it moved out of the way. False if there isn't the memory. */
static bool reserve(FetchConn *conn, size_t want) {
    if (conn->pos > 0) {
        memmove(conn->buf, conn->buf + conn->pos, conn->len - conn->pos);
        conn->len -= conn->pos;
        conn->pos = 0;
    }
    if (conn->cap - conn->len >= want) return true;
    if (want > SIZE_MAX / 4 - conn->len) return false; /* where doubling would wrap around */
    size_t cap = conn->cap;
    while (cap - conn->len < want) cap *= 2;
    char *grown = realloc(conn->buf, cap);
    if (!grown) return false;
    conn->buf = grown;
    conn->cap = cap;
    return true;
}

static Moved fill(FetchCall *c, FetchConn *conn) {
    if (!reserve(conn, 2048)) abort();
    size_t got = 0;
    const Moved moved = read_some(c, conn, conn->buf + conn->len, conn->cap - conn->len, &got);
    if (moved == MOVED_DATA) conn->len += got;
    return moved;
}

/* OpenSSL encrypts all it's given before it comes back, if the socket has room, so it's handed pieces, for the sake of everything else waiting to run. */
static bool write_tls(FetchCall *c, FetchConn *conn, const char *from, size_t len, Moved *moved) {
    while (len > 0) {
        const size_t piece = len < BURST_BYTES ? len : BURST_BYTES;
        const FetchTlsIo wrote = sl_fetch_tls_ops->write(conn->tls, from, piece, c->why, sizeof c->why);
        if (wrote == FETCH_TLS_DONE) {
            from += piece;
            len -= piece;
            if (take_turns(c, piece)) continue;
            *moved = MOVED_CANCELLED;
            return false;
        }
        if (wrote != FETCH_TLS_WANT_READ && wrote != FETCH_TLS_WANT_WRITE) {
            *moved = wrote == FETCH_TLS_FAILED ? MOVED_TLS : MOVED_GONE;
            return false;
        }
        c->burst = 0;
        const SlFdWait waited = sl_fd_wait(conn->fd, wrote == FETCH_TLS_WANT_WRITE, c->finish_by);
        if (waited != SL_FD_READY) {
            *moved = waited == SL_FD_TIMEOUT ? MOVED_TIMEOUT : MOVED_CANCELLED;
            return false;
        }
    }
    return true;
}

static Moved write_request(FetchCall *c, FetchConn *conn, SlString *body) {
    if (c->files) return sl_fetch_file_ops->send(c, conn, body);
    const size_t body_len = (size_t)body->len;
    if (conn->tls) {
        Moved moved = MOVED_DATA;
        if (c->request_len + body_len <= TLS_RECORD) {
            char *joined = malloc(c->request_len + body_len + 1);
            if (!joined) abort();
            memcpy(joined, c->request, c->request_len);
            memcpy(joined + c->request_len, body->bytes, body_len);
            const bool sent = write_tls(c, conn, joined, c->request_len + body_len, &moved);
            free(joined);
            return sent ? MOVED_DATA : moved;
        }
        if (!write_tls(c, conn, c->request, c->request_len, &moved)) return moved;
        return write_tls(c, conn, body->bytes, body_len, &moved) ? MOVED_DATA : moved;
    }
    struct iovec iov[2] = {{c->request, c->request_len}, {(void *)body->bytes, body_len}};
    struct msghdr message = {.msg_iov = iov, .msg_iovlen = body_len ? 2 : 1};
    while (message.msg_iovlen > 0) {
        const ssize_t sent = sl_io_sendmsg(conn->fd, &message);
        if (sent < 0) {
            if (errno == EINTR) continue;
            if (errno != EAGAIN) return MOVED_GONE;
            c->burst = 0;
            const SlFdWait waited = sl_fd_wait(conn->fd, true, c->finish_by);
            if (waited == SL_FD_TIMEOUT) return MOVED_TIMEOUT;
            if (waited == SL_FD_CANCELLED) return MOVED_CANCELLED;
            continue;
        }
        size_t left = (size_t)sent;
        while (message.msg_iovlen > 0 && left >= message.msg_iov->iov_len) {
            left -= message.msg_iov->iov_len;
            message.msg_iov++;
            message.msg_iovlen--;
        }
        if (message.msg_iovlen > 0) {
            message.msg_iov->iov_base = (char *)message.msg_iov->iov_base + left;
            message.msg_iov->iov_len -= left;
        }
        if (!take_turns(c, (size_t)sent)) return MOVED_CANCELLED;
    }
    return MOVED_DATA;
}

/*
 * A body that isn't all in memory: files read as they're sent, which `sl_fetch_add_file` sets up, and pieces the program gives as it goes, through
 * `sl_fetch_begin`. Both go through `send_watching` over HTTP/1.1 and `sl_fetch_h2_ops->data` over HTTP/2, a run at a time, and a program with neither has none of
 * this in it.
 *
 * Such a body can take a long time to send, and a server can answer before it has all of it: that it's too large, or that it isn't allowed. So while one goes up
 * over HTTP/1.1, what the server has said is looked at between runs, and while the socket's full. Without that, a server that answered and stopped reading
 * would only ever be a request that timed out, and one that answered and closed would be a broken pipe.
 */
#define FILE_PIECE FETCH_FILE_PIECE
/* While the socket's full, how often what the server has said is looked at, as one task can't wait for a socket both ways. */
#define LOOKS_MS 20

/*
 * What the server has said so far, without waiting for any of it and without taking any of it: it's read into the connection's buffer, where `read_head` finds it
 * later, and only looked through here. MOVED_DATA to carry on sending. MOVED_EOF once there's a final response of 300 or over, or something that can't be a
 * response, or more than a head can be: nothing more of the body goes, and `read_head` says what it was. MOVED_GONE if the server has closed.
 *
 * A response under 300 doesn't stop the body, as a server may answer as it reads. It does stop the looking, since everything after its head is its own body,
 * which is nothing to read until the request has gone.
 */
static Moved look_early(FetchCall *c, FetchConn *conn) {
    c->since_look = 0;
    if (c->head_waiting) return MOVED_DATA;
    if (!reserve(conn, 2048)) abort();
    char *into = conn->buf + conn->len;
    const size_t room = conn->cap - conn->len;
    size_t got = 0;
    if (conn->tls) {
        bool empty = false;
        const FetchTlsIo io = sl_fetch_tls_ops->read(conn->tls, into, room, &got, &empty, c->why, sizeof c->why);
        if (io == FETCH_TLS_WANT_READ) conn->must_wait = true;
        if (io == FETCH_TLS_WANT_READ || io == FETCH_TLS_WANT_WRITE) return MOVED_DATA;
        if (io == FETCH_TLS_FAILED) return MOVED_TLS; /* and `c->why` has what failed */
        if (io != FETCH_TLS_DONE) return MOVED_GONE;
        conn->must_wait = empty;
    } else {
        const ssize_t taken = sl_io_read(conn->fd, into, room);
        if (taken < 0 && errno == EAGAIN) conn->must_wait = true;
        if (taken < 0 && (errno == EAGAIN || errno == EINTR)) return MOVED_DATA;
        if (taken <= 0) return MOVED_GONE;
        got = (size_t)taken;
        conn->must_wait = got < room;
    }
    conn->len += got;
    c->responded = true;
    /* Past any interim responses, such as `100 Continue`, which stay where they are for `read_head`, and more of them than it takes are its to refuse. */
    const char *at = conn->buf + conn->pos;
    size_t left = conn->len - conn->pos;
    for (int interim = 0;; interim++) {
        if (interim > MAX_INTERIM) return MOVED_EOF;
        size_t scanned = 0;
        const int64_t found = sl_fetch_scan_head(at, left, &scanned);
        if (found < 0) return MOVED_EOF;
        if (found == 0) return (int64_t)(conn->len - conn->pos) >= c->max_head ? MOVED_EOF : MOVED_DATA;
        FetchHead head;
        if (sl_fetch_parse_head(at, (size_t)found, &head)) return MOVED_EOF;
        if (head.status >= 300 || head.status == 101) return MOVED_EOF;
        if (head.status >= 200) {
            c->head_waiting = true;
            return MOVED_DATA;
        }
        at += found;
        left -= (size_t)found;
    }
}

/* Waits for the socket, to write to or to read from, a short while at a time, with a look at what the server has said before each. MOVED_DATA is that it's
 * worth trying again, whether or not the socket said so. */
static Moved wait_looking(FetchCall *c, FetchConn *conn, bool write) {
    c->burst = 0;
    const Moved said = look_early(c, conn);
    if (said != MOVED_DATA) return said;
    const uint64_t now = sl_now_ns();
    if (now >= c->finish_by) return MOVED_TIMEOUT;
    uint64_t until = now + LOOKS_MS * 1000000ull;
    if (until > c->finish_by) until = c->finish_by;
    return sl_fd_wait(conn->fd, write, until) == SL_FD_CANCELLED ? MOVED_CANCELLED : MOVED_DATA;
}

/* All of one run over HTTP/1.1: MOVED_DATA once it has gone, MOVED_EOF or MOVED_GONE as `look_early` gives them, or why it stopped. */
static Moved send_run(FetchCall *c, FetchConn *conn, const char *from, size_t len) {
    while (len > 0) {
        size_t wrote = 0;
        if (conn->tls) {
            /* OpenSSL encrypts all it's given before it comes back, so it's handed pieces, and has to be handed the same piece again if it couldn't finish. */
            const size_t piece = len < BURST_BYTES ? len : BURST_BYTES;
            const FetchTlsIo io = sl_fetch_tls_ops->write(conn->tls, from, piece, c->why, sizeof c->why);
            if (io == FETCH_TLS_WANT_READ || io == FETCH_TLS_WANT_WRITE) {
                const Moved waited = wait_looking(c, conn, io == FETCH_TLS_WANT_WRITE);
                if (waited != MOVED_DATA) return waited;
                continue;
            }
            if (io != FETCH_TLS_DONE) return io == FETCH_TLS_FAILED ? MOVED_TLS : MOVED_GONE;
            wrote = piece;
        } else {
            const ssize_t sent = sl_io_write(conn->fd, from, len);
            if (sent < 0 && errno == EINTR) continue;
            if (sent < 0 && errno == EAGAIN) {
                const Moved waited = wait_looking(c, conn, true);
                if (waited != MOVED_DATA) return waited;
                continue;
            }
            if (sent < 0) return MOVED_GONE;
            wrote = (size_t)sent;
        }
        from += wrote;
        len -= wrote;
        if (!take_turns(c, wrote)) return MOVED_CANCELLED;
    }
    return MOVED_DATA;
}

/* A run, and before it a look at what the server has said, if a file's run has gone since the last one, and before each piece the program made, which can
 * be small and a long time coming. A socket that takes everything never waits, and so would never look. */
static Moved send_watching(FetchCall *c, FetchConn *conn, const char *from, size_t len) {
    if (c->pushing || c->since_look >= FILE_PIECE) {
        const Moved looked = look_early(c, conn);
        if (looked != MOVED_DATA) return looked;
    }
    c->since_look += len;
    return send_run(c, conn, from, len);
}

static const char CHANGED[] = "a file in the body got shorter while it was being sent, or couldn't be read";

/* The files are read by where in the body a run is, so a request that's sent again reads them again. Each is as long as it was when it was added, since the
 * request has said how long its body is by the time any of it goes. */
static size_t file_piece(FetchCall *c, SlString *body, uint64_t at, size_t most, const char **piece) {
    uint64_t before = 0; /* how much of the files comes before `at` */
    for (size_t i = 0; i < c->file_count; i++) {
        const FetchFile *f = &c->files[i];
        const uint64_t starts = f->at + before;
        if (at < starts) {
            *piece = body->bytes + (at - before);
            return starts - at < most ? (size_t)(starts - at) : most;
        }
        if (at < starts + f->len) {
            size_t n = starts + f->len - at < most ? (size_t)(starts + f->len - at) : most;
            if (n > FILE_PIECE) n = FILE_PIECE;
            if (!c->file_piece) c->file_piece = malloc(FILE_PIECE);
            if (!c->file_piece) abort();
            const int64_t got = sl_fs_pread(f->fd, c->file_piece, n, (int64_t)(f->from + (at - starts)), sl_blocking_fs);
            if (sl_unwinding) return 0;
            if (got != (int64_t)n) {
                say(c, FETCH_BAD_REQUEST, CHANGED);
                return 0;
            }
            *piece = c->file_piece;
            return n;
        }
        before += f->len;
    }
    *piece = body->bytes + (at - before);
    return (uint64_t)body->len - (at - before) < most ? (size_t)((uint64_t)body->len - (at - before)) : most;
}

/* The file whose part of the body `at` is in, with where in the file that is and how much of its part is left from there, or NULL if `at` is in the body's own bytes. */
static const FetchFile *file_at(FetchCall *c, uint64_t at, uint64_t *from, uint64_t *left) {
    uint64_t before = 0; /* as in `file_piece` */
    for (size_t i = 0; i < c->file_count; i++) {
        const FetchFile *f = &c->files[i];
        const uint64_t starts = f->at + before;
        if (at < starts) return NULL;
        if (at < starts + f->len) {
            *from = f->from + (at - starts);
            *left = starts + f->len - at;
            return f;
        }
        before += f->len;
    }
    return NULL;
}

/*
 * `len` bytes of a file from `from`, over HTTP/1.1 without TLS, with sendfile, so the kernel moves them from the file to the socket and they never pass through
 * the program. As `send_watching` does for a run in memory, what the server has said is looked at between runs, and while the socket's full. `*sent` is how many
 * went. MOVED_DATA once all have, or once sendfile turns out not to work here, as it says before anything goes, with `*refused` set for the rest to go the
 * other way.
 *
 * A short send is the socket being full, and only moves `from` on: what didn't go is asked for again from there. Whatever stops this partway leaves the
 * server with part of a body whose length the head said, so the connection can't be used again, and isn't: `answered` keeps one for another request only
 * if all of this one went.
 */
static Moved send_file_direct(FetchCall *c, FetchConn *conn, int file, uint64_t from, uint64_t len, uint64_t *sent, bool *refused) {
    int64_t at = (int64_t)from;
    *sent = 0;
    while (*sent < len) {
        if (c->since_look >= FILE_PIECE) {
            const Moved looked = look_early(c, conn);
            if (looked != MOVED_DATA) return looked;
        }
        const size_t run = len - *sent < BURST_BYTES ? (size_t)(len - *sent) : BURST_BYTES;
        const int64_t n = sl_send_file(conn->fd, file, &at, run);
        if (sl_unwinding) return MOVED_CANCELLED; /* cancelled while it was on the pool */
        if (n > 0) {
            *sent += (uint64_t)n;
            c->since_look += (size_t)n;
            if (!take_turns(c, (size_t)n)) return MOVED_CANCELLED;
            continue;
        }
        if (n == 0) { /* the file ends before the part of it that was to go: it got shorter */
            say(c, FETCH_BAD_REQUEST, CHANGED);
            return MOVED_CANCELLED;
        }
        if (errno == EINTR) continue;
        if (errno == EAGAIN) {
            const Moved waited = wait_looking(c, conn, true);
            if (waited != MOVED_DATA) return waited;
            continue;
        }
        if (errno == ENOSYS || errno == EINVAL) {
            *refused = true;
            return MOVED_DATA;
        }
        return MOVED_GONE;
    }
    return MOVED_DATA;
}

/* The request, then its body a run at a time: a file's part with sendfile where it can be, and otherwise read a piece at a time and written. Having said why, if
 * a run of the body can't be had, it stops as a cancelled request does, which says nothing more. */
static Moved send_with_files(FetchCall *c, FetchConn *conn, SlString *body) {
    const uint64_t total = (uint64_t)body->len + c->files_len;
    c->head_waiting = false;
    c->since_look = 0;
    bool refused = conn->tls != NULL;
    Moved moved = send_watching(c, conn, c->request, c->request_len);
    for (uint64_t at = 0; moved == MOVED_DATA && at < total;) {
        uint64_t from, left;
        const FetchFile *f = refused ? NULL : file_at(c, at, &from, &left);
        if (f) {
            uint64_t sent;
            moved = send_file_direct(c, conn, f->fd, from, left, &sent, &refused);
            at += sent;
            continue;
        }
        const char *piece;
        const size_t len = file_piece(c, body, at, FILE_PIECE, &piece);
        if (len == 0) return MOVED_CANCELLED;
        at += len;
        moved = send_watching(c, conn, piece, len);
    }
    return moved;
}

static void files_done(FetchCall *c) {
    for (size_t i = 0; i < c->file_count; i++) close(c->files[i].fd);
    free(c->files);
}

void sl_fetch_add_file(FetchCall *c, int64_t at, SlString *path, int64_t offset, int64_t length) {
    static const FetchFileOps OPS = {file_piece, send_with_files, files_done};
    static const char NOT_READ[] = "a file for the body can't be read: %s";
    static const char NOT_A_FILE[] = "what's there isn't a file";
    static const char TOO_SHORT[] = "a file for the body is %lld bytes, and it was to send %lld from byte %lld";
    if (c->kind) return;
    sl_fetch_file_ops = &OPS;
    if (offset < 0 || length < -1) {
        say(c, FETCH_BAD_REQUEST, "a file's `offset` and `length` can't be negative");
        return;
    }
    SL_TEST_READS(path);
    /* A FIFO with nobody writing to it would never open otherwise. */
    const int fd = strlen(path->bytes) == (size_t)path->len ? open(path->bytes, O_RDONLY | O_CLOEXEC | O_NONBLOCK) : -1;
    struct stat found;
    const char *wrong = fd < 0 ? strerror(strlen(path->bytes) == (size_t)path->len ? errno : EINVAL) : fstat(fd, &found) != 0 ? strerror(errno) : !S_ISREG(found.st_mode) ? NOT_A_FILE : NULL;
    char why[200];
    if (wrong) {
        snprintf(why, sizeof why, NOT_READ, wrong);
    } else if (offset > found.st_size || (length >= 0 && length > found.st_size - offset)) {
        /* Not past its end, as the request says how long its body is before any of it goes. A `length` of nothing from its very end is fine. */
        snprintf(why, sizeof why, TOO_SHORT, (long long)found.st_size, (long long)(length < 0 ? 0 : length), (long long)offset);
        wrong = why;
    }
    FetchFile *grown = wrong ? NULL : realloc(c->files, (c->file_count + 1) * sizeof *grown);
    if (!wrong && !grown) abort();
    if (wrong) {
        if (fd >= 0) close(fd);
        say(c, FETCH_BAD_REQUEST, why);
        return;
    }
    const uint64_t len = (uint64_t)(length < 0 ? found.st_size - offset : length);
    c->files = grown;
    c->files[c->file_count++] = (FetchFile){.fd = fd, .at = (uint64_t)at, .from = (uint64_t)offset, .len = len};
    c->files_len += len;
}

static Exchanged moved_badly(FetchCall *c, Moved moved, const char *cut_short) {
    switch (moved) {
    case MOVED_TIMEOUT: say(c, FETCH_TIMEOUT_REQUEST, ""); break;
    case MOVED_TLS: c->kind = FETCH_TLS; break;
    case MOVED_CUT_SHORT:
    case MOVED_EOF:
    case MOVED_GONE: say(c, FETCH_CLOSED, cut_short); break;
    case MOVED_DATA:
    case MOVED_CANCELLED: break;
    }
    return EXCHANGE_FAILED;
}

#define body_room sl_fetch_body_room
bool sl_fetch_body_room(FetchCall *c, size_t want) {
    const size_t total = c->body_len + want;
    if (total > (size_t)c->max_body) {
        say(c, FETCH_TOO_LARGE_BODY, "");
        return false;
    }
    if (total + 1 <= c->body_cap) return true;
    size_t cap = c->body_cap ? c->body_cap : INITIAL_BUFFER;
    while (cap < total + 1) cap *= 2;
    /* How much this asks for is up to a server, as far as `maxBody` says, so not getting it is that server's problem and not the program's. */
    char *grown = realloc(c->body, cap);
    if (!grown) {
        say(c, FETCH_TOO_LARGE_BODY, "");
        return false;
    }
    c->body = grown;
    c->body_cap = cap;
    return true;
}

static Exchanged read_length(FetchCall *c, FetchConn *conn) {
    const size_t want = (size_t)c->head.content_length;
    if (c->head.content_length > c->max_body) { /* refused before any of it is read */
        say(c, FETCH_TOO_LARGE_BODY, "");
        return EXCHANGE_FAILED;
    }
    if (want == 0) return EXCHANGED;
    /* Exactly that, since it stays with the string as long as the program keeps it. */
    c->body = malloc(want + 1);
    if (!c->body) {
        say(c, FETCH_TOO_LARGE_BODY, "");
        return EXCHANGE_FAILED;
    }
    c->body_cap = want + 1;
    size_t have = conn->len - conn->pos;
    if (have > want) have = want;
    if (have) memcpy(c->body, conn->buf + conn->pos, have);
    conn->pos += have;
    c->body_len = have;
    while (c->body_len < want) {
        size_t got = 0;
        const Moved moved = read_some(c, conn, c->body + c->body_len, want - c->body_len, &got);
        if (moved != MOVED_DATA) return moved_badly(c, moved, "the connection closed in the middle of the response's body");
        c->body_len += got;
    }
    return EXCHANGED;
}

/* What's wrong with a chunked body, where trailers past the limit are a head that's too large, as they are over HTTP/2. */
static void chunks_wrong(FetchCall *c, const char *wrong) {
    if (wrong == TRAILERS_TOO_LONG) {
        say(c, FETCH_TOO_LARGE_HEAD, "");
    } else {
        say(c, FETCH_BROKEN, wrong);
    }
}

/* What a chunked body's last read of its trailers found, kept for `sl_fetch_trailers`. */
static void keep_trailers(FetchCall *c, const FetchChunks *s) {
    if (!s->tail_len) return;
    char *grown = realloc(c->trailers, c->trailers_len + s->tail_len);
    if (!grown) abort();
    memcpy(grown + c->trailers_len, s->tail, s->tail_len);
    c->trailers = grown;
    c->trailers_len += s->tail_len;
}

/* A body whose length isn't known is read straight into where it's going, as `read_length` reads one whose length is, rather than through the connection's
 * buffer, which is only 4 KiB. This is the least a read has room for, short of the limit, and as the body grows by doubling, later reads have more. */
#define BODY_PIECE 65536

/* A read of what's next straight into the body, into all the room it has, which is made at least BODY_PIECE or the `most` that's left under `maxBody`. NULL
 * if nothing came, with how it went in `*moved`. */
static char *read_into_body(FetchCall *c, FetchConn *conn, size_t most, size_t *got, Moved *moved) {
    if (!body_room(c, most < BODY_PIECE ? most : BODY_PIECE)) {
        *moved = MOVED_CANCELLED; /* having said why */
        return NULL;
    }
    char *into = c->body + c->body_len;
    *got = 0;
    *moved = read_some(c, conn, into, c->body_cap - c->body_len - 1, got);
    return *moved == MOVED_DATA ? into : NULL;
}

static Exchanged read_chunks(FetchCall *c, FetchConn *conn) {
    FetchChunks chunks = {0};
    for (;;) {
        while (conn->pos < conn->len && !chunks.done) {
            size_t used = 0, run = 0;
            const char *from = NULL;
            const char *wrong = sl_fetch_chunks(&chunks, conn->buf + conn->pos, conn->len - conn->pos, (size_t)c->max_head, &used, &from, &run);
            if (wrong) {
                chunks_wrong(c, wrong);
                return EXCHANGE_FAILED;
            }
            keep_trailers(c, &chunks);
            if (run) {
                if (!body_room(c, run)) return EXCHANGE_FAILED;
                memcpy(c->body + c->body_len, from, run);
                c->body_len += run;
            }
            conn->pos += used;
        }
        if (chunks.done) return EXCHANGED;
        /* What came with the head is in, and the rest goes straight into the body, with what frames each chunk taken out in place, as `sl_fetch_next` does. At
         * the limit, a read goes into the buffer instead, to see whether there's any more. */
        const size_t under = (size_t)c->max_body - c->body_len;
        if (under == 0) {
            const Moved moved = fill(c, conn);
            if (moved != MOVED_DATA) return moved_badly(c, moved, "the connection closed in the middle of a chunked body");
            continue;
        }
        size_t got;
        Moved moved;
        const char *raw = read_into_body(c, conn, under, &got, &moved);
        if (!raw) return moved_badly(c, moved, "the connection closed in the middle of a chunked body");
        size_t at = 0;
        while (at < got && !chunks.done) {
            size_t used = 0, run = 0;
            const char *from = NULL;
            const char *wrong = sl_fetch_chunks(&chunks, raw + at, got - at, (size_t)c->max_head, &used, &from, &run);
            if (wrong) {
                chunks_wrong(c, wrong);
                return EXCHANGE_FAILED;
            }
            keep_trailers(c, &chunks);
            if (run && from != c->body + c->body_len) memmove(c->body + c->body_len, from, run);
            c->body_len += run;
            at += used;
        }
        if (c->body_len > (size_t)c->max_body) {
            say(c, FETCH_TOO_LARGE_BODY, "");
            return EXCHANGE_FAILED;
        }
        /* Whatever came after the end goes where `answered` looks for it. */
        if (at < got) {
            if (!reserve(conn, got - at)) abort();
            memcpy(conn->buf + conn->len, raw + at, got - at);
            conn->len += got - at;
        }
    }
}

static Exchanged read_until_close(FetchCall *c, FetchConn *conn) {
    for (;;) {
        const size_t have = conn->len - conn->pos;
        if (have) {
            if (!body_room(c, have)) return EXCHANGE_FAILED;
            memcpy(c->body + c->body_len, conn->buf + conn->pos, have);
            c->body_len += have;
            conn->pos = conn->len;
        }
        /* Straight into the body, as for chunks, and at the limit into the buffer, to see whether there's more. */
        const size_t under = (size_t)c->max_body - c->body_len;
        Moved moved;
        if (under > 0) {
            size_t got;
            if (read_into_body(c, conn, under, &got, &moved)) c->body_len += got;
            if (c->body_len > (size_t)c->max_body) {
                say(c, FETCH_TOO_LARGE_BODY, "");
                return EXCHANGE_FAILED;
            }
        } else {
            moved = fill(c, conn);
        }
        if (moved == MOVED_EOF) return EXCHANGED;
        /* Closing is all that says where a body with no length ends, so over TLS it has to be a real goodbye: otherwise anyone on the way can cut a response short. */
        if (moved == MOVED_CUT_SHORT && conn->tls) {
            say(c, FETCH_BROKEN, "a body with no length ended without TLS saying goodbye, so it might have been cut short");
            return EXCHANGE_FAILED;
        }
        if (moved != MOVED_DATA) return moved_badly(c, moved, "the connection failed in the middle of a body with no length");
    }
}

static Exchanged read_head(FetchCall *c, FetchConn *conn) {
    for (int interim = 0;; interim++) {
        size_t scanned = 0;
        int64_t found;
        for (;;) {
            found = sl_fetch_scan_head(conn->buf + conn->pos, conn->len - conn->pos, &scanned);
            if (found != 0) break;
            if ((int64_t)(conn->len - conn->pos) >= c->max_head) {
                say(c, FETCH_TOO_LARGE_HEAD, "");
                return EXCHANGE_FAILED;
            }
            /* Moving what's there along doesn't change where `scanned` is from: that's from where this head starts. */
            const Moved moved = fill(c, conn);
            if (moved != MOVED_DATA) {
                if (!c->responded && (moved == MOVED_EOF || moved == MOVED_GONE || moved == MOVED_CUT_SHORT)) return EXCHANGE_STALE;
                return moved_badly(c, moved, "the connection closed in the middle of the response's head");
            }
            c->responded = true;
        }
        if (found < 0) {
            say(c, FETCH_BROKEN, "a line of its head doesn't end in CRLF");
            return EXCHANGE_FAILED;
        }
        if (found > c->max_head) {
            say(c, FETCH_TOO_LARGE_HEAD, "");
            return EXCHANGE_FAILED;
        }
        const char *wrong = sl_fetch_parse_head(conn->buf + conn->pos, (size_t)found, &c->head);
        if (wrong) {
            say(c, FETCH_BROKEN, wrong);
            return EXCHANGE_FAILED;
        }
        if (c->head.status == 101 && !c->upgrade) {
            say(c, FETCH_BROKEN, "it wants to switch protocols, which nothing asked for");
            return EXCHANGE_FAILED;
        }
        if (c->head.status >= 200 || c->head.status == 101) {
            sl_release(c->head_text);
            c->head_text = sl_string_copy_valid(conn->buf + conn->pos + c->head.lines_at, (int64_t)c->head.lines_len);
            conn->pos += (size_t)found;
            return EXCHANGED;
        }
        /* `100 Continue` and the like say more's to come. */
        if (interim == MAX_INTERIM) {
            say(c, FETCH_BROKEN, "it sent too many interim responses");
            return EXCHANGE_FAILED;
        }
        conn->pos += (size_t)found;
    }
}

/* Whether what's been read has nothing past the end of the response. If it has, this client has lost its place with the server, and whatever comes next could
 * be taken for the answer to something else. What's still to be read isn't looked for here, which would cost a call each time: a kept connection is looked at
 * by `still_quiet` before it's used again, and one with anything on it isn't. */
static bool nothing_more(FetchConn *conn) { return conn->pos >= conn->len; }

/* What came back over HTTP/1.1, once a request has been written, with how the writing went. `*reusable` is whether the connection can carry another. Always
 * inline, as is `acquire`, so that a program whose bodies are all in memory has them once, in `sl_fetch_run`, as it did before a body could come in steps. */
__attribute__((always_inline)) static inline Exchanged answered(FetchCall *c, FetchConn *conn, Moved wrote, bool *reusable) {
    *reusable = false;
    /* The other side can have closed in the middle of this because it had something to say, such as that it's too much, so a failure here still goes on to read it.
     * So does a body that stopped going because the server had answered already, which is MOVED_EOF. */
    if (wrote != MOVED_DATA && wrote != MOVED_GONE && wrote != MOVED_EOF) return moved_badly(c, wrote, "the connection closed while the request was being sent");
    Exchanged read = read_head(c, conn);
    if (read != EXCHANGED) return read;

    if (c->streaming) {
        if (c->is_head || c->head.status == 204 || c->head.status == 304) {
            c->stream_end = STREAM_NONE;
        } else if (c->head.chunked) {
            c->stream_end = STREAM_CHUNKS;
        } else if (c->head.has_length) {
            if (c->head.content_length > c->max_body) {
                say(c, FETCH_TOO_LARGE_BODY, "");
                return EXCHANGE_FAILED;
            }
            c->stream_end = STREAM_LENGTH;
            c->left = (uint64_t)c->head.content_length;
        } else {
            c->stream_end = STREAM_CLOSE;
        }
        /* As for a body read whole, below, once it has ended. */
        c->stream_keeps = c->stream_end != STREAM_CLOSE && c->head.keep_alive && wrote == MOVED_DATA && c->max_idle > 0;
        return EXCHANGE_STREAMING;
    }

    bool framed = true;
    if (c->is_head || c->head.status == 204 || c->head.status == 304) { /* no body, whatever the headers say */
    } else if (c->head.chunked) {
        read = read_chunks(c, conn);
    } else if (c->head.has_length) {
        read = read_length(c, conn);
    } else {
        framed = false;
        read = read_until_close(c, conn);
    }
    if (read != EXCHANGED) return read;
    if (framed && !nothing_more(conn)) {
        say(c, FETCH_BROKEN, "it sent more than the response it said it was");
        return EXCHANGE_FAILED;
    }
    /* Only if all of the request went: after anything less, the server is still waiting for the rest of a body, or has closed. */
    *reusable = framed && c->head.keep_alive && wrote == MOVED_DATA && c->max_idle > 0;
    return EXCHANGED;
}

static Exchanged exchange(FetchCall *c, FetchConn *conn, SlString *body, bool *reusable) { return answered(c, conn, write_request(c, conn, body), reusable); }

/* A whole request over HTTP/2, whose body is in memory, or in files that are read a run at a time. Each run is read before `data` is asked to send it, so
 * that reading a file, which parks, never comes between HTTP/2's look at its windows and what it takes from them. */
static Exchanged exchange_h2(FetchCall *c, FetchConn *conn, SlString *body) {
    const uint64_t total = (uint64_t)body->len + c->files_len;
    sl_fetch_h2_ops->open(c, conn, (int64_t)total);
    Moved moved = MOVED_DATA;
    if (!c->files) {
        if (total > 0) moved = sl_fetch_h2_ops->data(c, body->bytes, (size_t)total, true);
    } else {
        for (uint64_t at = 0; moved == MOVED_DATA && at < total;) {
            const char *from;
            const size_t len = sl_fetch_file_ops->piece(c, body, at, FETCH_FILE_PIECE, &from);
            /* Not getting a run has said why, and stops as a cancelled request does. */
            if (len == 0) {
                moved = MOVED_CANCELLED;
                break;
            }
            at += len;
            moved = sl_fetch_h2_ops->data(c, from, len, at == total);
        }
    }
    return sl_fetch_h2_ops->close(c, moved);
}

/* What `sl_fetch_run` and `sl_fetch_begin` are given, kept, and whether the request can go at all: false, having said why. `*config` is which trust it goes
 * with, and 0 for plain HTTP. */
static bool set_out(FetchCall *c, int64_t tls_config, int64_t connect_ms, int64_t total_ms, int64_t max_head, int64_t max_body, int64_t max_idle, int64_t idle_ms, int64_t *config) {
    c->max_head = max_head;
    c->max_body = max_body;
    c->max_idle = max_idle;
    c->idle_ms = idle_ms;
    c->finish_by = sl_deadline_ms(total_ms); /* a request's, whole */
    const uint64_t connect_by = sl_deadline_ms(connect_ms); /* a request's connecting */
    c->connect_by = connect_by < c->finish_by ? connect_by : c->finish_by; /* a request connects by the sooner */
    if (c->parsed.https && !tls_config) { /* a request's `https://` */
        say(c, FETCH_TLS, "this client has no TLS, and that's an `https://` URL. It's `fetch.client(tls: fetch.systemCerts())`, or `fetch.caFile(path)`, which is what links OpenSSL");
        return false;
    }
    *config = c->parsed.https ? tls_config : 0;
    c->connect_ms = connect_ms;
    c->h2_ok = (*config || c->h2_plain) && sl_fetch_h2_ops->wanted(c, *config);
    return true;
}

/* A connection for `c` to go on: one over HTTP/2 that has room, one kept from before, or a new one. NULL having said why not, or having said nothing if this
 * is being cancelled. */
__attribute__((always_inline)) static inline FetchConn *acquire(FetchCall *c, int64_t config) {
    for (;;) {
        FetchConn *conn = c->h2_ok ? sl_fetch_h2_ops->find(c, config) : NULL;
        if (!conn && !c->retried) conn = idle_take(c, config);
        c->reused = conn != NULL;
        if (conn) return conn;
        if (!c->h2_ok) return open_connection(c, config, false);
        /* A connection there is full, or someone else is already connecting there, and what they get may be for sharing. Not to a server that's known to choose
         * HTTP/1.1, where each has always made its own connection, and waiting for someone else's would only be a wait. A request whose time ran out while it
         * waited for a stream has said so. */
        const bool shares = sl_fetch_h2_ops->knows(c, config) == FETCH_PLACE_UNKNOWN;
        if (shares && sl_fetch_h2_ops->wait_for_dial(c, config)) continue;
        if (sl_unwinding || c->kind) return NULL;
        if (shares) sl_fetch_h2_ops->dialing(c, config, true);
        conn = open_connection(c, config, true);
        const bool spoke = conn && sl_fetch_h2_ops->chosen(conn);
        if (conn) sl_fetch_h2_ops->learned(c, config, spoke ? FETCH_PLACE_UNKNOWN : FETCH_PLACE_HTTP1);
        if (spoke && !sl_fetch_h2_ops->start(c, conn)) conn = NULL;
        if (shares) sl_fetch_h2_ops->dialing(c, config, false);
        return conn;
    }
}

static const char STALE_KEPT[] = "a connection kept from before closed with no answer to this, and it might have been acted on, so it isn't sent twice";
static const char STALE_NEW[] = "the connection closed with no answer";

void sl_fetch_run(FetchCall *c, int64_t tls_config, SlString *body, int64_t connect_ms, int64_t total_ms, int64_t max_head, int64_t max_body, int64_t max_idle, int64_t idle_ms) {
    if (c->kind) return;
    int64_t config;
    if (!set_out(c, tls_config, connect_ms, total_ms, max_head, max_body, max_idle, idle_ms, &config)) return;
    build_request(c, (int64_t)((uint64_t)body->len + c->files_len));
    for (;;) {
        FetchConn *conn = acquire(c, config);
        if (!conn) break;
        if (conn->h2) {
            const Exchanged done = exchange_h2(c, conn, body);
            /* The server said it never looked at this, so sending it again can't send it twice, whatever it is. Only a few times, as a server that keeps saying so won't stop. */
            if (done == EXCHANGE_AGAIN && c->resent < MAX_RESENT && !sl_unwinding) {
                c->resent++;
                continue;
            }
            if (done == EXCHANGE_AGAIN) say(c, FETCH_CLOSED, "the server turned this away each time it was sent, without acting on it");
            /* The server says this must be asked over HTTP/1.1, which also means it did nothing with it. That's remembered, as a server that wants that once tends to
             * want it every time. */
            if (done == EXCHANGE_HTTP1 && !sl_unwinding) {
                sl_fetch_h2_ops->learned(c, config, FETCH_PLACE_HTTP1_REQUIRED);
                c->h2_ok = false;
                c->resent++;
                continue;
            }
            /* The rule below, for a connection that was there before this and closed without a word. */
            if (done == EXCHANGE_STALE && c->reused && c->idempotent && !c->retried) {
                c->retried = true;
                continue;
            }
            if (done == EXCHANGE_STALE) say(c, FETCH_CLOSED, c->reused ? STALE_KEPT : STALE_NEW);
            break;
        }
        bool reusable;
        const Exchanged done = exchange(c, conn, body, &reusable);
        if (done == EXCHANGE_STREAMING) {
            c->open = conn;
            break;
        }
        if (done == EXCHANGED && reusable) {
            sl_fetch_idle_put(conn, c);
            break;
        }
        conn_close(conn);
        /*
         * A kept connection closing as a request goes out is ordinary: servers do it when they've had enough of waiting. Nothing's been heard, so the server may or may not have acted
         * on it, and only what can be sent twice can find out by resending. It's the only retry. A new connection doing the same means the server has
         * something against this request. A body with files in it is read from them again, by where each run is.
         */
        if (done == EXCHANGE_STALE && c->reused && c->idempotent) {
            c->retried = true;
            continue;
        }
        if (done == EXCHANGE_STALE) say(c, FETCH_CLOSED, c->reused ? STALE_KEPT : STALE_NEW);
        break;
    }
    c->took_ms = (int64_t)((sl_now_ns() - c->started) / 1000000ull);
}

int64_t sl_fetch_kind(FetchCall *c) { return c->kind; }
SlString *sl_fetch_why(FetchCall *c) { return sl_string_copy_valid(c->why, (int64_t)strlen(c->why)); }
SlString *sl_fetch_host(FetchCall *c) { return sl_string_copy(c->parsed.host, (int64_t)strlen(c->parsed.host)); }
int64_t sl_fetch_port(FetchCall *c) { return c->parsed.port; }
bool sl_fetch_responded(FetchCall *c) { return c->responded; }
int64_t sl_fetch_status(FetchCall *c) { return c->head.status; }
int64_t sl_fetch_took_ms(FetchCall *c) { return c->took_ms; }
bool sl_fetch_reused(FetchCall *c) { return c->reused; }
bool sl_fetch_retried(FetchCall *c) { return c->retried || c->resent > 0; }
void sl_fetch_versions(FetchCall *c, int64_t which) {
    c->http1_only = which == 0;
    c->h2_plain = which == 2;
}
int64_t sl_fetch_protocol(FetchCall *c) { return c->head.status == 0 ? 0 : c->was_h2 ? 20 : c->head.http10 ? 10 : 11; }

static SlString EMPTY = SL_LITERAL("");
SlString *sl_fetch_empty(void) { return &EMPTY; }

SlString *sl_fetch_head(FetchCall *c) {
    SlString *head = c->head_text;
    c->head_text = NULL;
    return head ? head : &EMPTY;
}

SlString *sl_fetch_body(FetchCall *c) {
    if (c->body_len == 0) return &EMPTY;
    char *body = c->body;
    /* What grew as it went only keeps what it needs. */
    if (c->body_cap > c->body_len + 1) {
        char *smaller = realloc(body, c->body_len + 1);
        if (smaller) body = smaller;
    }
    body[c->body_len] = 0;
    c->body = NULL;
    return sl_string_take(body, (int64_t)c->body_len);
}

SlString *sl_fetch_trailers(FetchCall *c) { return c->trailers_len ? sl_string_copy_valid(c->trailers, (int64_t)c->trailers_len) : &EMPTY; }

SlString *sl_fetch_method(FetchCall *c) { return sl_string_copy(c->method, (int64_t)c->method_len); }

/*
 * A body given a piece at a time. A function of the program's makes the pieces, and C can't call it, so this is `sl_fetch_run` in steps, with the program's
 * own code running between them: `begin` gets a connection and sends the head, `push` sends a piece, and `end` reads the response. Between steps this task
 * holds its HTTP/1.1 connection, or its HTTP/2 stream, and nothing else of the connection's. Over HTTP/2 other tasks can read and write the connection
 * meanwhile, and what they find for this stream waits on it until the next step looks. If none does, what the server has said is read when a step next has
 * to wait, for room in a window or in the socket, and a stream that has ended gets no more room.
 *
 * What's different from a body in memory is that it isn't here to send again: the program would have to make it again, and only the program knows whether it
 * would come out the same. So nothing here sends a request twice: a kept connection that turns out to have closed, or a server that says it never looked at the
 * request, is a failure that says so.
 */
static Moved push_now(FetchCall *c, const char *from, size_t len, bool ends) {
    /* Whoever makes the pieces can take as long as it likes. Wherever it waits, fetch.slop stops it when the request's time is up, but one that holds the
     * thread can't be stopped, so a piece it sends after that is refused here. It's said as this end's own failure, and not left for HTTP/2 to find: nobody was
     * listening to the connection meanwhile, so its silence says nothing against it. */
    if (sl_now_ns() >= c->finish_by) {
        say(c, FETCH_TIMEOUT_REQUEST, "");
        return MOVED_TIMEOUT;
    }
    if (c->stream) return sl_fetch_h2_ops->data(c, from, len, ends);
    if (c->push_length >= 0) return len ? send_watching(c, c->up, from, len) : MOVED_DATA;
    /* A chunk: its size in hex, the bytes, and CRLF, and at the end a chunk of nothing with no trailers after it. One that fits goes as one write, so it's one
     * packet, or one TLS record, and not three. */
    static const char LAST[] = "0\r\n\r\n";
    char size[20];
    const size_t digits = len ? (size_t)snprintf(size, sizeof size, "%zx\r\n", len) : 0;
    const size_t last = ends ? sizeof LAST - 1 : 0;
    if (len + 32 <= FILE_PIECE) {
        if (!c->file_piece) c->file_piece = malloc(FILE_PIECE);
        if (!c->file_piece) abort();
        char *to = c->file_piece;
        size_t n = 0;
        if (len) {
            memcpy(to, size, digits);
            memcpy(to + digits, from, len);
            memcpy(to + digits + len, "\r\n", 2);
            n = digits + len + 2;
        }
        memcpy(to + n, LAST, last);
        return n + last ? send_watching(c, c->up, to, n + last) : MOVED_DATA;
    }
    Moved moved = send_watching(c, c->up, size, digits);
    if (moved == MOVED_DATA) moved = send_watching(c, c->up, from, len);
    if (moved == MOVED_DATA) moved = send_watching(c, c->up, ends ? "\r\n0\r\n\r\n" : "\r\n", 2 + last);
    return moved;
}

void sl_fetch_begin(FetchCall *c, int64_t tls_config, int64_t length, int64_t connect_ms, int64_t total_ms, int64_t max_head, int64_t max_body, int64_t max_idle, int64_t idle_ms) {
    if (c->kind) return;
    c->pushing = true;
    c->push_length = length < 0 ? -1 : length;
    c->up_moved = MOVED_DATA;
    if (!set_out(c, tls_config, connect_ms, total_ms, max_head, max_body, max_idle, idle_ms, &c->up_config)) return;
    build_request(c, c->push_length);
    FetchConn *conn = acquire(c, c->up_config);
    if (!conn) return;
    if (conn->h2) {
        sl_fetch_h2_ops->open(c, conn, c->push_length);
        return;
    }
    c->up = conn;
    c->head_waiting = false;
    c->since_look = 0;
    c->up_moved = send_watching(c, conn, c->request, c->request_len);
}

/* Whether there's any use in another piece: not once the request has failed, or once no more of its body is wanted. */
static bool wants(const FetchCall *c) { return !c->kind && (c->up || c->stream) && c->up_moved == MOVED_DATA; }
bool sl_fetch_wants(int64_t sending) { return wants((FetchCall *)(intptr_t)sending); }

bool sl_fetch_alongside(FetchCall *c) {
    c->alongside = c->stream && c->streaming && wants(c);
    return c->alongside;
}

void sl_fetch_open_ended(FetchCall *c) { c->open_ended = true; }

bool sl_fetch_unanswered(FetchCall *c) { return c->alongside && c->open_ended && !c->kind; }

static const char NOT_AGAIN[] = "the server turned this away without acting on it, and a body made in pieces isn't made again, so it wasn't sent again";
static const char NOT_KEPT[] = "a connection kept from before closed with no answer to this, and a body made in pieces isn't made again, so it wasn't sent again";

/* What a server saying it never looked at a request, or wanting it over HTTP/1.1, or the connection closing first, comes to for a body made in pieces. */
static void not_again(FetchCall *c, Exchanged done) {
    if (done == EXCHANGE_HTTP1) sl_fetch_h2_ops->learned(c, c->up_config, FETCH_PLACE_HTTP1_REQUIRED);
    if (done == EXCHANGE_AGAIN || done == EXCHANGE_HTTP1) say(c, FETCH_CLOSED, NOT_AGAIN);
    if (done == EXCHANGE_STALE) say(c, FETCH_CLOSED, c->reused ? NOT_KEPT : STALE_NEW);
}

/* A panic of the task making the body, said again where the answer's side next asks, once. */
static void panic_again(FetchCall *c) {
    char *said = c->panicked;
    if (!said) return;
    c->panicked = NULL;
    sl_panic_soft("fetch", said);
    free(said);
}

void sl_fetch_panicked(int64_t sending, SlString *why) {
    FetchCall *c = (FetchCall *)(intptr_t)sending;
    if (c->orphaned || c->panicked) return;
    c->panicked = strndup(why->bytes, (size_t)why->len);
    if (!c->panicked) abort();
    if (!c->kind) say(c, FETCH_BAD_REQUEST, "its body couldn't be made, as what made it panicked");
}

void sl_fetch_answer(FetchCall *c) {
    if (c->alongside && !c->responded && !c->kind) {
        not_again(c, sl_fetch_h2_ops->answer(c));
        c->took_ms = (int64_t)((sl_now_ns() - c->started) / 1000000ull);
    }
    panic_again(c);
}

/* How a piece went. An answer going alongside that ended while it went has said no more is wanted, and a piece that went all the same doesn't undo that. */
static void went(FetchCall *c, Moved moved) {
    if (!(c->alongside && c->up_moved == MOVED_EOF)) c->up_moved = moved;
}

void sl_fetch_push(int64_t sending, SlString *piece) {
    FetchCall *c = (FetchCall *)(intptr_t)sending;
    if (!wants(c) || piece->len == 0) return;
    const uint64_t len = (uint64_t)piece->len;
    if (c->push_length >= 0) {
        /* More than it said, which anything is once a piece has made it whole. That piece is still here, as `held`, so the server never gets a body it
         * could take for the one that was meant. */
        if (len > (uint64_t)c->push_length - c->pushed) {
            snprintf(c->why, sizeof c->why, "its body is more than the %lld bytes its `length` said", (long long)c->push_length);
            c->kind = FETCH_BAD_REQUEST;
            return;
        }
        c->pushed += len;
        if (c->pushed == (uint64_t)c->push_length) {
            sl_retain(piece);
            c->held = piece;
            return;
        }
    } else {
        c->pushed += len;
    }
    went(c, push_now(c, piece->bytes, (size_t)len, false));
}

/* Whoever makes the pieces has failed, which fails the request with what it said. `end` then resets the stream or closes the connection. */
void sl_fetch_fail(int64_t sending, SlString *why) {
    FetchCall *c = (FetchCall *)(intptr_t)sending;
    /* A body going alongside an answer that has ended needn't have been made, and its failure doesn't change how the request went. */
    if (c->kind || (c->alongside && c->up_moved == MOVED_EOF)) return;
    snprintf(c->why, sizeof c->why, "its body couldn't be made: %.*s", (int)(why->len < 200 ? why->len : 200), why->bytes);
    c->kind = FETCH_BAD_REQUEST;
}

/* How long the request has left, rounded up, for what stops the program's function when that runs out. */
int64_t sl_fetch_time_left_ms(int64_t sending) {
    const FetchCall *c = (FetchCall *)(intptr_t)sending;
    const uint64_t now = sl_now_ns();
    return now >= c->finish_by ? 0 : (int64_t)((c->finish_by - now + 999999) / 1000000);
}

/* The program's function was stopped because the request's time ran out, which is the request's own failure, as it would be if C had found it. */
void sl_fetch_out_of_time(int64_t sending) {
    FetchCall *c = (FetchCall *)(intptr_t)sending;
    if (!c->kind) say(c, FETCH_TIMEOUT_REQUEST, "");
}

void sl_fetch_end(int64_t sending) {
    FetchCall *c = (FetchCall *)(intptr_t)sending;
    if (!c->up && !c->stream) {
        /* It never got as far as a connection, and `begin` has said why. */
        c->took_ms = (int64_t)((sl_now_ns() - c->started) / 1000000ull);
        return;
    }
    if (wants(c)) {
        if (c->push_length >= 0 && c->pushed < (uint64_t)c->push_length) {
            snprintf(c->why, sizeof c->why, "its body ended after %llu bytes, and its `length` said %lld", (unsigned long long)c->pushed, (long long)c->push_length);
            c->kind = FETCH_BAD_REQUEST;
        } else if (c->held) {
            went(c, push_now(c, c->held->bytes, (size_t)c->held->len, true));
        } else if (c->push_length != 0) {
            went(c, push_now(c, "", 0, true));
        }
    }
    if (c->alongside) {
        /* The answer is the reading task's, which also says how long it all took. */
        sl_fetch_h2_ops->sent(c, c->kind ? MOVED_CANCELLED : (Moved)c->up_moved);
        return;
    }
    if (c->stream) {
        /* A failure of this end's own, which has been said, resets the stream as a cancelled request does. */
        not_again(c, sl_fetch_h2_ops->close(c, c->kind ? MOVED_CANCELLED : (Moved)c->up_moved));
    } else {
        FetchConn *conn = c->up;
        c->up = NULL;
        bool reusable = false;
        /* After a failure of this end's own, the server has part of a body and is waiting for the rest, so there's nothing to read and the connection goes. */
        const Exchanged done = c->kind ? EXCHANGE_FAILED : answered(c, conn, (Moved)c->up_moved, &reusable);
        if (done == EXCHANGE_STREAMING) {
            c->open = conn;
            /* A library's stream that can go on for ever has `timeout` until its head is in, as over HTTP/2. */
            if (c->open_ended) c->finish_by = UINT64_MAX;
        } else if (done == EXCHANGED && reusable) {
            sl_fetch_idle_put(conn, c);
        } else {
            conn_close(conn);
        }
        if (done == EXCHANGE_STALE) say(c, FETCH_CLOSED, c->reused ? NOT_KEPT : STALE_NEW);
    }
    c->took_ms = (int64_t)((sl_now_ns() - c->started) / 1000000ull);
}

void sl_fetch_stream(FetchCall *c) { c->streaming = true; }

/* For events, which go on as long as the server has something to say: once its head is in, a stream has no limit on its time. */
void sl_fetch_unlimit(FetchCall *c) {
    c->finish_by = UINT64_MAX;
    /* Over HTTP/2, which can leave the connection with nothing on it that frees a place for what waits. */
    if (c->stream) sl_fetch_h2_ops->unlimited(c);
}

/* For an event stream's waits after attempts that fail: from `ms / 2` to `ms`, each as likely as the next. The pick is from the system's random bytes, a system
 * call for each, which is nothing next to the wait it's for, and nothing to seed or keep. In a simulated test it's from the test's own generator, so a seed
 * waits the same each time. Nothing needs it to be unpredictable, only different in each process, so if the system has none to give yet, or none at all, the
 * clock's nanoseconds will do; and `ms` is far below 2^64, so taking the remainder leans no way that matters. */
int64_t sl_fetch_spread(int64_t ms) {
    if (ms <= 0) return 0;
    uint64_t n = (uint64_t)sl_now_ns();
#ifdef SL_SIM
    if (sl_sim_run() != 0) n = sl_sim_draw();
    else
#endif
#if defined(__APPLE__)
        arc4random_buf(&n, sizeof n);
#else
        (void)!getrandom(&n, sizeof n, GRND_NONBLOCK);
#endif
    return ms / 2 + (int64_t)(n % (uint64_t)(ms - ms / 2 + 1));
}

static SlString *stream_over(FetchCall *c) {
    conn_close(c->open);
    c->open = NULL;
    return &EMPTY;
}

/* A streamed body that has ended as it should. Its connection is kept for another request if the response allowed that and nothing came after it, and closed
 * otherwise, as for a body read whole, except that what came after isn't a failure here: all of the body has been handed over by now. */
static void stream_ended(FetchCall *c) {
    FetchConn *conn = c->open;
    c->open = NULL;
    if (c->stream_keeps && nothing_more(conn)) {
        sl_fetch_idle_put(conn, c);
    } else {
        conn_close(conn);
    }
}

/* A piece is up to this, as `body.read()` on the server gives, read straight into the string that's handed over. The connection's own buffer stays at its 4
 * KiB, which every connection kept has, and is only read into for a head or what frames a chunk. */
#define STREAM_PIECE 65536

/* Up to `most` bytes of a body, into a block of their own: what one read finds, parking until there's something, and then over TLS, where a read is one
 * record, the records that are already here. NULL if nothing came, with how it went in `*moved`. */
static char *read_piece(FetchCall *c, FetchConn *conn, size_t most, size_t *got, Moved *moved) {
    char *piece = malloc(most + 1);
    if (!piece) abort();
    *got = 0;
    *moved = read_some(c, conn, piece, most, got);
    if (*moved != MOVED_DATA) {
        free(piece);
        return NULL;
    }
    while (conn->tls && *got < most && !conn->must_wait) {
        size_t more = 0;
        bool empty = false;
        const FetchTlsIo io = sl_fetch_tls_ops->read(conn->tls, piece + *got, most - *got, &more, &empty, c->why, sizeof c->why);
        /* Anything but more is for the next read_some to find again and say. */
        if (io == FETCH_TLS_WANT_READ) conn->must_wait = true;
        if (io != FETCH_TLS_DONE) break;
        conn->must_wait = empty;
        *got += more;
        c->burst += more;
    }
    if (*got < most) {
        char *smaller = realloc(piece, *got + 1);
        if (smaller) piece = smaller;
    }
    piece[*got] = 0;
    return piece;
}

/* The next piece of a streamed body as it arrives, parking until there is one, or "" at its end or on a failure, which `kind` says. It's counted against
 * `maxBody` and the request's time as a whole body would be. */
SlString *sl_fetch_next(FetchCall *c) {
    if (c->stream) {
        SlString *piece = sl_fetch_h2_ops->next(c);
        if (!c->panicked) return piece;
        sl_release(piece);
        panic_again(c);
        return &EMPTY;
    }
    FetchConn *conn = c->open;
    if (!conn || c->kind) return &EMPTY;
    for (;;) {
        /* First what came in the buffer with the head, and then, once that's gone, the rest read straight into pieces. */
        const char *from = conn->buf + conn->pos;
        size_t run = 0;
        switch (c->stream_end) {
        case STREAM_LENGTH:
            if (c->left == 0) {
                stream_ended(c);
                return &EMPTY;
            }
            run = conn->len - conn->pos;
            if (run > c->left) run = (size_t)c->left;
            conn->pos += run;
            c->left -= run;
            break;
        case STREAM_CHUNKS:
            while (conn->pos < conn->len && !c->chunks.done && !run) {
                size_t used = 0;
                const char *wrong = sl_fetch_chunks(&c->chunks, conn->buf + conn->pos, conn->len - conn->pos, (size_t)c->max_head, &used, &from, &run);
                if (wrong) {
                    chunks_wrong(c, wrong);
                    return stream_over(c);
                }
                keep_trailers(c, &c->chunks);
                conn->pos += used;
            }
            if (!run && c->chunks.done) {
                stream_ended(c);
                return &EMPTY;
            }
            break;
        case STREAM_CLOSE:
            run = conn->len - conn->pos;
            conn->pos += run;
            break;
        default: stream_ended(c); return &EMPTY;
        }
        if (run) {
            c->streamed += run;
            if (c->streamed > (uint64_t)c->max_body) {
                say(c, FETCH_TOO_LARGE_BODY, "");
                return stream_over(c);
            }
            /* It's copied before anything can read into the buffer again, or the connection is let go of. */
            SlString *piece = sl_string_copy(from, (int64_t)run);
            if (c->stream_end == STREAM_LENGTH && c->left == 0) stream_ended(c);
            return piece;
        }
        /* With a length, never past the body, which is all that a chunked body or one that ends with its connection can't say. */
        const size_t most = c->stream_end == STREAM_LENGTH && c->left < STREAM_PIECE ? (size_t)c->left : STREAM_PIECE;
        size_t got = 0;
        Moved moved;
        char *piece = read_piece(c, conn, most, &got, &moved);
        if (piece && c->stream_end == STREAM_CHUNKS) {
            /* A chunked body's data is moved together over what framed it, in place. */
            size_t at = 0, kept = 0;
            while (at < got && !c->chunks.done) {
                size_t used = 0, data_len = 0;
                const char *data = NULL;
                const char *wrong = sl_fetch_chunks(&c->chunks, piece + at, got - at, (size_t)c->max_head, &used, &data, &data_len);
                if (wrong) {
                    free(piece);
                    chunks_wrong(c, wrong);
                    return stream_over(c);
                }
                keep_trailers(c, &c->chunks);
                if (data_len) memmove(piece + kept, data, data_len);
                kept += data_len;
                at += used;
            }
            /* Whatever came after the end is the start of something nobody asked for. */
            if (at < got) c->stream_keeps = false;
            got = kept;
            piece[got] = 0;
            if (!got) {
                free(piece);
                if (!c->chunks.done) continue;
                stream_ended(c);
                return &EMPTY;
            }
        }
        if (piece) {
            c->streamed += got;
            if (c->streamed > (uint64_t)c->max_body) {
                free(piece);
                say(c, FETCH_TOO_LARGE_BODY, "");
                return stream_over(c);
            }
            if (c->stream_end == STREAM_LENGTH) c->left -= got;
            if ((c->stream_end == STREAM_LENGTH && c->left == 0) || (c->stream_end == STREAM_CHUNKS && c->chunks.done)) stream_ended(c);
            return sl_string_take(piece, (int64_t)got);
        }
        if (moved == MOVED_EOF && c->stream_end == STREAM_CLOSE) return stream_over(c);
        if (moved == MOVED_CUT_SHORT && conn->tls && c->stream_end == STREAM_CLOSE) {
            say(c, FETCH_BROKEN, "a body with no length ended without TLS saying goodbye, so it might have been cut short");
            return stream_over(c);
        }
        if (moved != MOVED_DATA) {
            (void)moved_badly(c, moved, "the connection closed in the middle of the response's body");
            return stream_over(c);
        }
    }
}

SlString *sl_fetch_shown_url(FetchCall *c) {
    const FetchUrl *u = &c->parsed;
    if (!u->port) return sl_string_copy("(no URL)", 8);
    size_t path = 0;
    while (path < u->target_len && c->url[u->target_at + path] != '?') path++;
    const bool asked = path < u->target_len;
    char *text;
    int n = asprintf(&text, "%s://%.*s%s%.*s%s", u->https ? "https" : "http", (int)u->authority_len, c->url + u->authority_at, u->target_needs_slash ? "/" : "", (int)path, c->url + u->target_at, asked ? "?***" : "");
    if (n < 0) abort();
    return sl_string_take(text, n);
}

/*
 * A WebSocket's client end. The handshake is a request like any other, on a connection of its own that never goes back to the pool, and a `101` is the only answer that keeps it. After
 * that the connection is the socket's: one task reads frames, answers pings and the close, and anyone can send, one frame at a time, masked as a client's must be. `webSocket` in
 * fetch.slop has the rest; websocket.h is what this shares with the server.
 */
typedef struct FetchSocket {
    FetchConn *conn;
    WsReader reader;
    bool writing; /* someone's sending, and nobody else can go between the bytes of their frame */
    bool close_sent, over, broken, garbled, last_look;
    uint64_t skip, close_by;
    int64_t frame_ms; /* how long it waits for more of a frame that has started to arrive, and how long a send can wait for the server to take any of it */
    int64_t unsent_seen; /* what was queued in the socket when a send last looked, for `ws_note_taken` */
    size_t burst; /* the bytes read since the reader last parked or gave way, with `WS_FRAME_COST` more for each frame */
    int peer_code;
    SlString *peer_reason, *protocol;
} FetchSocket;

#define WS_CLOSE_WAIT_MS 1000
#define WS_POLL_MS 1
/* What a frame counts as towards `BURST_BYTES`, besides its own bytes, as one that's empty still costs a turn of the loop and, for a PING, a PONG written back: so
 * the reader gives way after about a thousand of those, a few milliseconds' work. */
#define WS_FRAME_COST 256

/* Whether a response header contains this word, as `Upgrade` and `Connection` must. */
static bool head_says(SlString *head, const char *name, const char *word) {
    const char *key, *value;
    size_t key_len, value_len;
    for (int64_t i = 0; nth_header(head, i, &key, &key_len, &value, &value_len); i++) {
        if (name_is(key, key_len, name) && has_token(value, value_len, word)) return true;
    }
    return false;
}

static bool head_value(SlString *head, const char *name, const char **value, size_t *value_len) {
    const char *key;
    size_t key_len;
    for (int64_t i = 0; nth_header(head, i, &key, &key_len, value, value_len); i++) {
        if (name_is(key, key_len, name)) return true;
    }
    return false;
}

/* Asks for a socket, and on a `101` that says the right things, it's this call's, for `sl_fetch_ws_take`. Anything else is a failure as any request's would be, and a status other
 * than `101` is FETCH_DECLINED, with its head and body read as they'd be for any response. `protocols` are the subprotocols to offer, comma-separated, possibly none. */
void sl_fetch_ws_open(FetchCall *c, int64_t tls_config, SlString *protocols, int64_t connect_ms, int64_t total_ms, int64_t max_head, int64_t max_message) {
    if (c->kind) return;
    c->max_head = max_head;
    c->max_body = max_message;
    c->max_idle = 1; /* only so the request doesn't say `Connection: close`: it says `Upgrade` */
    c->finish_by = sl_deadline_ms(total_ms);
    const uint64_t connect_by = sl_deadline_ms(connect_ms);
    c->connect_by = connect_by < c->finish_by ? connect_by : c->finish_by;
    if (c->parsed.https && !tls_config) {
        say(c, FETCH_TLS, "this client has no TLS, and that's a `wss://` URL. It's `fetch.client(tls: fetch.systemCerts())`, or `fetch.caFile(path)`, which is what links OpenSSL");
        return;
    }
    uint8_t nonce[16];
    ws_random(nonce, sizeof nonce);
    char key[25];
    ws_base64(nonce, sizeof nonce, key);
    char accept[29];
    ws_accept(key, 24, accept);
    /* The handshake is this client's to say, so a caller's header that says any of it is refused, as `Upgrade` and `Connection` always are. */
    static const char *const HANDSHAKE[] = {"Sec-WebSocket-Key", "Sec-WebSocket-Version", "Sec-WebSocket-Protocol", "Sec-WebSocket-Extensions"};
    for (size_t i = 0; i < sizeof HANDSHAKE / sizeof *HANDSHAKE; i++) {
        if (has_line(c, HANDSHAKE[i], strlen(HANDSHAKE[i]))) {
            snprintf(c->why, sizeof c->why, "the header `%s` is what this client says for a WebSocket, and `protocols:` is how to offer one", HANDSHAKE[i]);
            c->kind = FETCH_BAD_REQUEST;
            return;
        }
    }
    append_line(c, "Upgrade", 7, "websocket", 9);
    append_line(c, "Connection", 10, "Upgrade", 7);
    append_line(c, "Sec-WebSocket-Version", 21, "13", 2);
    append_line(c, "Sec-WebSocket-Key", 17, key, 24);
    if (protocols->len) sl_fetch_add_header(c, &(SlString)SL_LITERAL("Sec-WebSocket-Protocol"), protocols, false);
    if (c->kind) return;
    c->upgrade = true;
    build_request(c, 0);
    const int64_t config = c->parsed.https ? tls_config : 0;
    FetchConn *conn = open_connection(c, config, false);
    if (!conn) {
        c->took_ms = (int64_t)((sl_now_ns() - c->started) / 1000000ull);
        return;
    }
    const Moved wrote = write_request(c, conn, &EMPTY);
    Exchanged read = wrote == MOVED_DATA || wrote == MOVED_GONE ? read_head(c, conn) : moved_badly(c, wrote, "the connection closed while the handshake was being sent");
    if (read == EXCHANGE_STALE) {
        say(c, FETCH_CLOSED, "the connection closed with no answer");
        read = EXCHANGE_FAILED;
    }
    if (read == EXCHANGED && c->head.status != 101) {
        /* A refusal, read as any response is, so what it says can be read. */
        if (c->head.chunked) {
            read = read_chunks(c, conn);
        } else if (c->head.has_length) {
            read = read_length(c, conn);
        } else {
            read = read_until_close(c, conn);
        }
        if (read == EXCHANGED) say(c, FETCH_DECLINED, "");
        read = EXCHANGE_FAILED;
    }
    if (read == EXCHANGED) {
        const char *value;
        size_t value_len;
        if (!head_says(c->head_text, "Upgrade", "websocket") || !head_says(c->head_text, "Connection", "upgrade")) {
            say(c, FETCH_BROKEN, "it switched protocols, but not to a WebSocket");
            read = EXCHANGE_FAILED;
        } else if (!head_value(c->head_text, "Sec-WebSocket-Accept", &value, &value_len) || value_len != 28 || memcmp(value, accept, 28) != 0) {
            say(c, FETCH_BROKEN, "its `Sec-WebSocket-Accept` isn't the answer to the key that was sent");
            read = EXCHANGE_FAILED;
        }
    }
    if (read == EXCHANGED) {
        const char *value;
        size_t value_len;
        if (head_value(c->head_text, "Sec-WebSocket-Protocol", &value, &value_len)) {
            char chosen[256];
            const size_t n = value_len < sizeof chosen - 1 ? value_len : sizeof chosen - 1;
            memcpy(chosen, value, n);
            chosen[n] = 0;
            if (n == 0 || !has_token(protocols->bytes, (size_t)protocols->len, chosen)) {
                say(c, FETCH_BROKEN, "it chose a subprotocol that wasn't offered");
                read = EXCHANGE_FAILED;
            }
        }
    }
    c->took_ms = (int64_t)((sl_now_ns() - c->started) / 1000000ull);
    if (read != EXCHANGED) {
        conn_close(conn);
        return;
    }
    FetchSocket *s = calloc(1, sizeof *s);
    if (!s) abort();
    s->conn = conn;
    s->reader.from_client = false;
    s->reader.max_message = max_message;
    s->frame_ms = total_ms;
    s->peer_code = WS_ABNORMAL;
    const char *value;
    size_t value_len;
    s->protocol = head_value(c->head_text, "Sec-WebSocket-Protocol", &value, &value_len) ? sl_string_copy(value, (int64_t)value_len) : NULL;
    c->socket = s;
}

/* The socket a call opened, once, as a number that can cross into a task, or 0. */
int64_t sl_fetch_ws_take(FetchCall *c) {
    FetchSocket *s = c->socket;
    c->socket = NULL;
    return (int64_t)(intptr_t)s;
}

SlString *sl_fetch_ws_protocol(int64_t sock) {
    FetchSocket *s = (FetchSocket *)(intptr_t)sock;
    if (!s->protocol) return &EMPTY;
    sl_retain(s->protocol);
    return s->protocol;
}

/*
 * How long a send may go without the server taking any of it: the client's `timeout`, started again each time it takes some, as http.c's sends do with its
 * `readTimeout`. So a server that reads steadily, however slowly, gets all of a large message, and one that stops reading is given up on. What the kernel
 * accepts isn't what the server takes, so while a send waits for room it looks at how much is still queued in the socket, and less than last time is the server
 * taking some.
 */
static void ws_note_taken(FetchSocket *s, uint64_t *deadline) {
    const int64_t queued = sl_io_unsent(s->conn->fd);
    if (queued >= 0 && s->unsent_seen >= 0 && queued < s->unsent_seen) *deadline = sl_deadline_ms(s->frame_ms);
    s->unsent_seen = queued;
}

/* Parks until the socket may have room, as http.c's `wait_to_send` does. False once the server has taken nothing for the time a frame has, or the task is cancelled. */
static bool ws_wait_to_send(FetchSocket *s, uint64_t *deadline) {
    const uint64_t look = (uint64_t)(s->frame_ms > 4 ? s->frame_ms / 4 : 1) * 1000000ull;
    for (;;) {
        ws_note_taken(s, deadline);
        const uint64_t now = sl_now_ns();
        if (now >= *deadline) return false;
        const SlFdWait waited = sl_fd_wait(s->conn->fd, true, now + look < *deadline ? now + look : *deadline);
        if (waited == SL_FD_CANCELLED) return false;
        if (waited == SL_FD_READY) {
            ws_note_taken(s, deadline);
            return true;
        }
    }
}

/* All of it, or false. A reader waits to read and a writer waits to write, so when TLS wants the other, that's looked at again shortly rather than waited on. */
static bool ws_send_all(FetchSocket *s, const char *from, size_t len, uint64_t *deadline) {
    FetchConn *conn = s->conn;
    while (len > 0) {
        if (conn->tls) {
            char why[256];
            const FetchTlsIo wrote = sl_fetch_tls_ops->write(conn->tls, from, len, why, sizeof why);
            if (wrote == FETCH_TLS_DONE) {
                *deadline = sl_deadline_ms(s->frame_ms);
                return true;
            }
            if (wrote != FETCH_TLS_WANT_READ && wrote != FETCH_TLS_WANT_WRITE) return false;
            if (wrote == FETCH_TLS_WANT_READ) {
                ws_note_taken(s, deadline);
                if (sl_now_ns() >= *deadline) return false;
                sl_sleep_ms(WS_POLL_MS);
                if (sl_unwinding) return false;
            } else if (!ws_wait_to_send(s, deadline)) {
                return false;
            }
            continue;
        }
        const ssize_t sent = sl_io_write(conn->fd, from, len);
        if (sent > 0) {
            from += sent;
            len -= (size_t)sent;
            *deadline = sl_deadline_ms(s->frame_ms);
        } else if (sent < 0 && errno == EAGAIN) {
            if (!ws_wait_to_send(s, deadline)) return false;
        } else if (!(sent < 0 && errno == EINTR)) {
            return false;
        }
    }
    return true;
}

/* How much of a frame is masked and handed over at a time, as http.c hands OpenSSL 64 KiB, so the deadline moves on between pieces, and a large message
 * needs no copy of its own. */
#define WS_PIECE 65536

/* One frame, masked, and nothing once a close has gone. Whoever's writing goes first. */
static bool ws_client_write(FetchSocket *s, int opcode, const char *payload, size_t len) {
    while (s->writing && !sl_unwinding) sl_sleep_ms(1);
    if (sl_unwinding || s->close_sent || s->broken) return false;
    s->writing = true;
    uint8_t mask[4];
    ws_random(mask, sizeof mask);
    uint8_t head[14];
    const size_t head_len = ws_frame_head(head, opcode, len, mask);
    /* The payload is the caller's, so it's masked in a copy a piece at a time, with the head in front of the first. */
    char *out = malloc(head_len + (len < WS_PIECE ? len : WS_PIECE));
    if (!out) abort();
    memcpy(out, head, head_len);
    uint64_t deadline = sl_deadline_ms(s->frame_ms);
    s->unsent_seen = -1;
    bool sent = true;
    size_t at = 0, in_front = head_len;
    do {
        const size_t piece = len - at < WS_PIECE ? len - at : WS_PIECE;
        if (piece) memcpy(out + in_front, payload + at, piece);
        ws_mask((uint8_t *)out + in_front, piece, mask, at);
        sent = ws_send_all(s, out, in_front + piece, &deadline);
        at += piece;
        in_front = 0;
    } while (sent && at < len);
    free(out);
    if (opcode == WS_CLOSE) {
        s->close_sent = true;
        s->close_by = sl_deadline_ms(WS_CLOSE_WAIT_MS);
    }
    s->writing = false;
    if (!sent) {
        s->broken = true;
        sl_io_shutdown(s->conn->fd, SHUT_RD); /* wakes the reader, which sees it's over */
    }
    return sent;
}

bool sl_fetch_ws_send(int64_t sock, int64_t opcode, SlString *payload) {
    return ws_client_write((FetchSocket *)(intptr_t)sock, (int)opcode, payload->bytes, (size_t)payload->len);
}

static void ws_client_close(FetchSocket *s, int code, const char *reason, size_t reason_len) {
    uint8_t payload[125];
    const size_t n = ws_close_payload(payload, code, reason, reason_len);
    ws_client_write(s, WS_CLOSE, (const char *)payload, n);
}

void sl_fetch_ws_close(int64_t sock, int64_t code, SlString *reason) {
    FetchSocket *s = (FetchSocket *)(intptr_t)sock;
    if (!s->close_sent) ws_client_close(s, (int)code, reason->bytes, (size_t)reason->len);
}

typedef enum WsFilled { WS_FILLED, WS_ENDED, WS_LATE } WsFilled;

static WsFilled ws_client_fill(FetchSocket *s, uint64_t deadline) {
    FetchConn *conn = s->conn;
    for (;;) {
        if (conn->must_wait) {
            s->burst = 0;
            const SlFdWait waited = sl_fd_wait(conn->fd, false, deadline);
            if (waited == SL_FD_TIMEOUT) return WS_LATE;
            if (waited != SL_FD_READY) return WS_ENDED;
            conn->must_wait = false;
        }
        char *into = conn->buf + conn->len;
        const size_t room = conn->cap - conn->len;
        if (conn->tls) {
            char why[256];
            size_t got = 0;
            bool empty = false;
            switch (sl_fetch_tls_ops->read(conn->tls, into, room, &got, &empty, why, sizeof why)) {
            case FETCH_TLS_DONE:
                conn->len += got;
                conn->must_wait = empty;
                s->burst += got;
                return WS_FILLED;
            case FETCH_TLS_WANT_READ:
                conn->must_wait = true;
                continue;
            case FETCH_TLS_WANT_WRITE:
                if (deadline && sl_now_ns() >= deadline) return WS_LATE;
                sl_sleep_ms(WS_POLL_MS);
                if (sl_unwinding) return WS_ENDED;
                continue;
            default: return WS_ENDED;
            }
        }
        const ssize_t got = sl_io_read(conn->fd, into, room);
        if (got > 0) {
            conn->len += (size_t)got;
            conn->must_wait = (size_t)got < room;
            s->burst += (size_t)got; /* as it's read, so a frame of any size gives way as it comes, where one counted whole held the thread till its end */
            return WS_FILLED;
        }
        if (got == 0) return WS_ENDED;
        if (errno == EAGAIN) {
            conn->must_wait = true;
        } else if (errno != EINTR) {
            return WS_ENDED;
        }
    }
}

static void ws_client_fail(FetchSocket *s, int code, size_t used, size_t need) {
    ws_client_close(s, code, "", 0);
    s->reader.kind = 0;
    ws_drop_message(&s->reader);
    if (code == WS_TOO_BIG && used == 0) {
        s->skip = need;
    } else if (used == 0) {
        s->garbled = true;
        if (s->conn->tls) sl_fetch_tls_ops->finish(s->conn->tls);
        sl_io_shutdown(s->conn->fd, SHUT_WR);
    }
}

/* As the server's `sl_ws_read`: the next message's kind, or 0 once it's over. */
int64_t sl_fetch_ws_read(int64_t sock) {
    FetchSocket *s = (FetchSocket *)(intptr_t)sock;
    FetchConn *conn = s->conn;
    for (;;) {
        if (s->over || s->broken) {
            s->over = true;
            return 0;
        }
        /* A server that never lets the socket run dry would otherwise keep this task, and every other on its thread, from ever parking, as the other readers here
         * don't let it. Nothing points into the buffer at this point: a PING's PONG has gone. */
        if (s->burst >= BURST_BYTES) {
            s->burst = 0;
            sl_yield();
            if (sl_unwinding) {
                s->over = true;
                return 0;
            }
        }
        size_t have = conn->len - conn->pos, need = 0;
        if (s->garbled || s->skip) {
            const size_t drop = s->garbled || have < s->skip ? have : (size_t)s->skip;
            conn->pos += drop;
            if (!s->garbled) s->skip -= drop;
            have -= drop;
        }
        if (!s->garbled && !s->skip) {
            size_t used = 0, control_len = 0;
            int kind = 0, code = 0;
            const uint8_t *control = NULL;
            const WsStep step = ws_read_frame(&s->reader, (uint8_t *)conn->buf + conn->pos, have, &used, &need, &kind, &code, &control, &control_len);
            if (used) s->burst += WS_FRAME_COST; /* a frame or a piece of one, of any kind, an empty fragment too, beside its bytes */
            switch (step) {
            case WS_MESSAGE:
                conn->pos += used;
                if (s->close_sent) {
                    ws_drop_message(&s->reader);
                    continue;
                }
                return kind;
            case WS_GOT_PING:
                ws_client_write(s, WS_PONG, (const char *)control, control_len);
                conn->pos += used;
                continue;
            case WS_GOT_PONG:
                conn->pos += used;
                continue;
            case WS_GOT_CLOSE:
                s->peer_code = code;
                sl_release(s->peer_reason);
                s->peer_reason = sl_string_copy((const char *)control, (int64_t)control_len);
                conn->pos += used;
                if (!s->close_sent) {
                    uint8_t payload[2] = {(uint8_t)(code >> 8), (uint8_t)code};
                    ws_client_write(s, WS_CLOSE, (const char *)payload, code == WS_NO_STATUS ? 0 : 2);
                }
                s->over = true;
                return 0;
            case WS_FAILED:
                conn->pos += used;
                ws_client_fail(s, code, used, need);
                continue;
            case WS_MORE:
                break;
            }
            conn->pos += used;
            if (used) continue;
        }
        if (conn->pos == conn->len) {
            conn->pos = conn->len = 0;
            /* A large message doesn't keep its buffer for the rest of the socket, as on the server, once it's over. */
            if (conn->cap > 16 * INITIAL_BUFFER && !s->reader.kind) {
                char *smaller = realloc(conn->buf, INITIAL_BUFFER);
                if (smaller) {
                    conn->buf = smaller;
                    conn->cap = INITIAL_BUFFER;
                }
            }
        }
        size_t room = 0;
        uint8_t *at = s->garbled || s->skip || conn->len ? NULL : ws_rest_at(&s->reader, &room);
        /* A frame that says it's bigger than there's memory for is one that's too big, as on the server, and what follows it is dropped. */
        if (!at && !reserve(conn, (s->garbled || s->skip ? 0 : need) + 2048)) {
            ws_client_fail(s, WS_TOO_BIG, 0, 0);
            s->garbled = true;
            conn->pos = conn->len = 0;
            continue;
        }
        const bool started = conn->len > conn->pos || s->reader.kind;
        const uint64_t deadline = s->close_sent ? s->close_by : started ? sl_deadline_ms(s->frame_ms) : 0;
        /* The close's deadline is looked at here, before more is read and after what has been read is: a read that never waits would never see it, and the
         * server's own close may be among what's here. Past it, what has arrived by then is read once more, as this task may not have run until after it. */
        if (s->close_sent && sl_now_ns() >= s->close_by) {
            if (s->last_look) {
                s->over = true;
                return 0;
            }
            s->last_look = true;
        }
        if (at) {
            /* Read as if the message were the buffer, as the server does, which only this task looks at while it waits. */
            char *const buf = conn->buf;
            const size_t cap = conn->cap;
            conn->buf = (char *)at;
            conn->cap = room;
            const WsFilled filled = ws_client_fill(s, deadline);
            const size_t got = conn->len;
            conn->buf = buf;
            conn->cap = cap;
            conn->len = 0;
            if (filled == WS_FILLED) {
                size_t used = 0;
                int kind = 0, code = 0;
                const WsStep step = ws_read_rest(&s->reader, at, got, &used, &need, &kind, &code);
                if (step == WS_MESSAGE && !s->close_sent) return kind;
                if (step == WS_MESSAGE) ws_drop_message(&s->reader);
                if (step == WS_FAILED) ws_client_fail(s, code, used, 0);
                continue;
            }
            if (filled == WS_LATE && !s->close_sent) {
                ws_client_fail(s, WS_POLICY, 0, 0);
                continue;
            }
            s->over = true;
            return 0;
        }
        const WsFilled filled = ws_client_fill(s, deadline);
        if (filled == WS_FILLED) continue;
        if (filled == WS_LATE && !s->close_sent) {
            ws_client_fail(s, WS_POLICY, 0, 0);
            continue;
        }
        s->over = true;
        return 0;
    }
}

SlString *sl_fetch_ws_message(int64_t sock) {
    return ws_take_message(&((FetchSocket *)(intptr_t)sock)->reader);
}

SlString *sl_fetch_ws_text(int64_t sock) { return sl_fetch_ws_message(sock); }

int64_t sl_fetch_ws_peer_code(int64_t sock) { return ((FetchSocket *)(intptr_t)sock)->peer_code; }

SlString *sl_fetch_ws_peer_reason(int64_t sock) {
    FetchSocket *s = (FetchSocket *)(intptr_t)sock;
    if (!s->peer_reason) return &EMPTY;
    sl_retain(s->peer_reason);
    return s->peer_reason;
}

/* Over: the connection's closed, as a client's end of a socket is never kept. */
void sl_fetch_ws_free(int64_t sock) {
    FetchSocket *s = (FetchSocket *)(intptr_t)sock;
    if (!s) return;
    conn_close(s->conn);
    ws_reader_free(&s->reader);
    sl_release(s->peer_reason);
    sl_release(s->protocol);
    free(s);
}
