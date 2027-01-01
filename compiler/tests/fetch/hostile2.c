/*
 * hostile.c's sibling for HTTP/2: a server over TLS that's chosen by ALPN and is wrong on purpose, for `tests/fetch/test.sh`. What it does is what a request's path asks for, on that
 * request's stream, so a client under test can go through all of it one request at a time, and can have other requests on the same connection while it does. It only listens on
 * loopback. A connection has a thread that reads, and each request a thread that answers, so one that never does costs nothing.
 *
 *   hostile2 cert key    prints a port for each way a whole connection can be:
 *     port        as a server should be
 *     few         two streams at once, unless `/streams-later` says otherwise, a header table of nothing and windows of 1,000 bytes
 *     noack       never acknowledges SETTINGS
 *     nosettings  says something other than SETTINGS first
 *     silent      says nothing at all
 *     wide        windows as wide as they go, so only the socket holds a client back, for `/deafen` and `/pause-reading/MS`, which stop reading it
 *     none        allows no streams at all
 *     stallfirst  never shakes hands with the first to connect since `/counts` was last asked, and serves the rest
 *     both        has HTTP/1.1 too, for a client that offers nothing else, which answers anything with `over 1.1`
 *   and before those, `control`, plain HTTP/1.1, which says what the server has seen and opens its gate (see `events`). That's how a test waits for this
 *   end to have done something, and how a path here waits for a test to have everything in place, rather than either guessing how long that takes.
 *
 * It reads requests with lib/hpack.c and writes its own frames and header blocks by hand, as most of what it sends is nothing a library would agree to write. A path that isn't
 * listed is a 404, so a mistake in a test can't pass for what it was looking for.
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#include <openssl/err.h>
#include <openssl/sha.h>
#include <openssl/ssl.h>

#include "h2.h"
#include "hpack.h"

enum { MODE_GOOD, MODE_FEW, MODE_NOACK, MODE_NOSETTINGS, MODE_SILENT, MODE_WIDE, MODE_NONE, MODE_STALL_FIRST, MODE_BOTH, MODES };
static const char *const MODE_NAMES[MODES] = {"port", "few", "noack", "nosettings", "silent", "wide", "none", "stallfirst", "both"};

static SSL_CTX *tls;

/* What had happened when a request came, for what it waits for (see `wait_as`): how often the gate had been opened, its own place among requests, and how many
 * limits had been acknowledged. */
typedef struct Since {
    int64_t gate, asked, acked;
} Since;

/* What's come of a body that `/echo-live` hasn't sent back yet, which only grows as far as the windows given back allow, as they're given back as it's sent.
 * Once its answer is over, `over` says so: what's left of it and what comes after is thrown away, and given back to the connection's window at once, as any
 * server must, or each answer that ends with some of its body still to come leaves the connection's window smaller, until nothing can be sent on it. */
typedef struct Live {
    char *bytes;
    size_t len, cap;
    bool ended, over;
} Live;

#define SLOTS 64
typedef struct Slot {
    Live *live;
    uint32_t id;
    int64_t window; /* what this may still send on it */
    size_t received, head_size;
    bool answering, no_updates, went_away;
    bool ended; /* the client has sent all it's sending on it */
    bool counted; /* as one of what's open, which it stops being just before its answer ends, as that's when a client will think so */
    /* A slot is free once its `id` is 0, which it is from just before its stream's end is written (see `ended`): a client can start another stream as soon as
     * it has that end, and the slot is there for it. */
    Since since;
    char method[16], path[256];
    char head[2048]; /* what was asked with, a field to a line */
    SHA256_CTX hash; /* of the body so far, for `/echo-hash` */
} Slot;

typedef struct Conn {
    int fd, mode, number;
    SSL *ssl;
    pthread_mutex_t ssl_lock, write_turn, state;
    pthread_cond_t changed;
    _Atomic int refs;
    _Atomic bool gone;
    _Atomic bool mute; /* streams that come from now on are taken and counted, and never answered, as it's about to close */
    int64_t window, first_window;
    Slot slots[SLOTS];
    int open, pings_acked, asked_deaf;
    /* How many streams it allows at once, and the limits SETTINGS have said since that the client hasn't acknowledged, oldest first: each holds once it's
     * acknowledged, and ACKs come in the order of what they acknowledge, so a second can be said before the first is acknowledged. */
    int limit, coming[8], coming_count;
    uint32_t last_stream; /* the highest the client has opened, for a GOAWAY that lets all of those finish */
    uint32_t reset_ids[16]; /* the streams the client has reset on this connection, for `/flood-closed` */
    int reset_count;
    _Atomic int64_t deaf_until; /* nothing's read off the socket before then, on a clock of milliseconds */
    HpackDecoder decoder;
} Conn;

/* A limit on streams that the SETTINGS about to be sent say, which holds once the client acknowledges them. */
static void limit_coming(Conn *c, int limit) {
    pthread_mutex_lock(&c->state);
    if (c->coming_count < (int)(sizeof c->coming / sizeof c->coming[0])) c->coming[c->coming_count++] = limit;
    pthread_mutex_unlock(&c->state);
}

static pthread_mutex_t counts = PTHREAD_MUTEX_INITIALIZER;
static int count_get, count_post, count_put, count_conns, count_resets, count_peak, count_over, count_once;
/* How many streams a new `few` connection allows, which `/few-limit/N` sets. */
static _Atomic int few_limit = 2;
/* How many new `few` connections are closed 150 ms in with no handshake, which `/few-refuse/N` sets. */
static _Atomic int few_refusals;
/* Every `few` connection there is now, for `/goaway-few`, each until it's freed. */
static Conn *few_conns[4096];
static int few_count;
static _Atomic bool stalled_one; /* `stallfirst` has had the connection it never answers, since `/counts` was last asked */

static int64_t now_ms(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (int64_t)now.tv_sec * 1000 + now.tv_nsec / 1000000;
}

static void pause_ms(int ms) {
    const struct timespec wait = {ms / 1000, (long)(ms % 1000) * 1000000};
    nanosleep(&wait, NULL);
}

/*
 * What a test can wait for rather than for time to pass, each counted from the start and never set back, unlike `/counts`: requests that have come and
 * been taken (`asked`), SETTINGS that changed a limit and have been acknowledged (`acked`), GOAWAYs sent (`goaway`), handshakes finished (`shaken`), how
 * often the gate has been opened (`gate`), event streams `/events-end` has ended (`ended`), and PINGs the client has acknowledged (`heard`). Each counts
 * across every port and connection. The `control` port answers `/seen/NAME/N` once NAME has come to N, or with `never` and what it is after 10 s, and
 * `/open` opens the gate. A path can wait for those too, where it says how long to wait (`when`).
 */
enum { EV_ASKED, EV_ACKED, EV_GOAWAY, EV_SHAKEN, EV_GATE, EV_ENDED, EV_HEARD, EVENTS };
static const char *const EVENT_NAMES[EVENTS] = {"asked", "acked", "goaway", "shaken", "gate", "ended", "heard"};
static int64_t events[EVENTS];
static pthread_mutex_t events_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t events_changed = PTHREAD_COND_INITIALIZER;
#define EVENT_WAIT_MS 10000

static int64_t happened(int event) {
    pthread_mutex_lock(&events_lock);
    const int64_t now = ++events[event];
    pthread_cond_broadcast(&events_changed);
    pthread_mutex_unlock(&events_lock);
    return now;
}

/* Until `event` has come to `n`, for EVENT_WAIT_MS at most: whether it did, and where it is in `*now`. */
static bool await_event(int event, int64_t n, int64_t *now) {
    struct timespec until;
    clock_gettime(CLOCK_REALTIME, &until);
    until.tv_sec += EVENT_WAIT_MS / 1000;
    pthread_mutex_lock(&events_lock);
    int waited = 0;
    while (events[event] < n && waited != ETIMEDOUT) waited = pthread_cond_timedwait(&events_changed, &events_lock, &until);
    const bool came = events[event] >= n;
    if (now) *now = events[event];
    pthread_mutex_unlock(&events_lock);
    return came;
}

/*
 * How long a path waits before what it does, as it says: a number is that many milliseconds from when it starts. `gN` is N milliseconds after the gate is
 * next opened, which a test does once whatever this is to happen behind is in place, `aN` is until N more requests have come since this one, and `kN` until N
 * more limits have been acknowledged. False if what it waited for never came, which its answer says.
 */
static bool wait_as(const char *how, const Since *since) {
    const long long n = atoll(how + (how[0] >= '0' && how[0] <= '9' ? 0 : 1));
    bool came = true;
    if (how[0] == 'g') {
        came = await_event(EV_GATE, since->gate + 1, NULL);
    } else if (how[0] == 'a') {
        came = await_event(EV_ASKED, since->asked + n, NULL);
        return came;
    } else if (how[0] == 'k') {
        came = await_event(EV_ACKED, since->acked + n, NULL);
        return came;
    }
    if (n > 0) pause_ms((int)n);
    return came;
}

static void release(Conn *c) {
    if (atomic_fetch_sub(&c->refs, 1) != 1) return;
    pthread_mutex_lock(&counts);
    for (int i = 0; i < few_count; i++) {
        if (few_conns[i] != c) continue;
        few_conns[i] = few_conns[--few_count];
        break;
    }
    pthread_mutex_unlock(&counts);
    SSL_free(c->ssl);
    close(c->fd);
    sl_hpack_decoder_free(&c->decoder);
    free(c);
}

/* All of it, with nothing of anyone else's in between. */
static bool put(Conn *c, const void *data, size_t n) {
    const char *at = data;
    pthread_mutex_lock(&c->write_turn);
    while (n > 0 && !c->gone) {
        pthread_mutex_lock(&c->ssl_lock);
        const int sent = SSL_write(c->ssl, at, (int)n);
        const int why = sent > 0 ? 0 : SSL_get_error(c->ssl, sent);
        pthread_mutex_unlock(&c->ssl_lock);
        if (sent > 0) {
            at += sent;
            n -= (size_t)sent;
        } else if (why == SSL_ERROR_WANT_WRITE || why == SSL_ERROR_WANT_READ) {
            struct pollfd wait = {c->fd, POLLOUT, 0};
            poll(&wait, 1, 5);
        } else {
            c->gone = true;
        }
    }
    pthread_mutex_unlock(&c->write_turn);
    return !c->gone;
}

static bool frame(Conn *c, uint32_t length, int type, int flags, uint32_t stream, const void *payload, size_t given) {
    uint8_t *all = malloc(H2_FRAME_HEAD + given + 1);
    sl_h2_write_head(all, length, (uint8_t)type, (uint8_t)flags, stream);
    if (given) memcpy(all + H2_FRAME_HEAD, payload, given);
    const bool sent = put(c, all, H2_FRAME_HEAD + given);
    free(all);
    return sent;
}

static void ended(Conn *c, uint32_t stream);

/* A stream this resets has ended from just before the reset goes, as an answer's end has: see `headers`. */
static bool frame_u32(Conn *c, int type, uint32_t stream, uint32_t value) {
    const uint8_t payload[4] = {(uint8_t)(value >> 24), (uint8_t)(value >> 16), (uint8_t)(value >> 8), (uint8_t)value};
    if (type == H2_RST_STREAM && stream) ended(c, stream);
    return frame(c, 4, type, 0, stream, payload, 4);
}

/* A header block written by hand: each field as a literal that isn't indexed, with nothing Huffman-coded, so what's in a name or a value is whatever a test wants. */
typedef struct Block {
    uint8_t bytes[1 << 17];
    size_t len;
} Block;

static void number(Block *b, uint8_t pattern, int prefix, size_t value) {
    const size_t mask = ((size_t)1 << prefix) - 1;
    if (value < mask) {
        b->bytes[b->len++] = (uint8_t)(pattern | value);
        return;
    }
    b->bytes[b->len++] = (uint8_t)(pattern | mask);
    value -= mask;
    while (value >= 0x80) {
        b->bytes[b->len++] = (uint8_t)(0x80 | (value & 0x7f));
        value >>= 7;
    }
    b->bytes[b->len++] = (uint8_t)value;
}

static void field_n(Block *b, const char *name, const char *value, size_t value_len) {
    b->bytes[b->len++] = 0;
    number(b, 0, 7, strlen(name));
    memcpy(b->bytes + b->len, name, strlen(name));
    b->len += strlen(name);
    number(b, 0, 7, value_len);
    memcpy(b->bytes + b->len, value, value_len);
    b->len += value_len;
}

static void field(Block *b, const char *name, const char *value) { field_n(b, name, value, strlen(value)); }

/* An answer that ends here has ended from just before its end goes, as the client can start another as soon as it has it: see `ended`. */
static bool headers(Conn *c, uint32_t stream, const Block *b, bool end) {
    if (end) ended(c, stream);
    return frame(c, (uint32_t)b->len, H2_HEADERS, H2_END_HEADERS | (end ? H2_END_STREAM : 0), stream, b->bytes, b->len);
}

static Slot *slot_of(Conn *c, uint32_t id) {
    for (int i = 0; i < SLOTS; i++) {
        if (c->slots[i].id == id) return &c->slots[i];
    }
    return NULL;
}

/* A body, as much at a time as the client's windows allow, waiting for them to open. */
static bool data(Conn *c, uint32_t stream, const char *body, size_t len, bool end) {
    size_t sent = 0;
    do {
        pthread_mutex_lock(&c->state);
        Slot *s = slot_of(c, stream);
        int64_t room = 0;
        for (int waited = 0; s && !c->gone && len > sent; waited++) {
            room = c->window < s->window ? c->window : s->window;
            if (room > 0 || waited > 3000) break;
            struct timespec until;
            clock_gettime(CLOCK_REALTIME, &until);
            until.tv_nsec += 10000000;
            if (until.tv_nsec >= 1000000000) {
                until.tv_sec++;
                until.tv_nsec -= 1000000000;
            }
            pthread_cond_timedwait(&c->changed, &c->state, &until);
            s = slot_of(c, stream);
        }
        if (!s || c->gone || (len > sent && room <= 0)) {
            pthread_mutex_unlock(&c->state);
            return false;
        }
        if (room > 16384) room = 16384;
        if ((size_t)room > len - sent) room = (int64_t)(len - sent);
        c->window -= room;
        s->window -= room;
        pthread_mutex_unlock(&c->state);
        const bool last = sent + (size_t)room == len;
        if (last && end) ended(c, stream);
        if (!frame(c, (uint32_t)room, H2_DATA, last && end ? H2_END_STREAM : 0, stream, body + sent, (size_t)room)) return false;
        sent += (size_t)room;
    } while (sent < len);
    return true;
}

static bool respond(Conn *c, uint32_t stream, const char *status, const char *body, size_t len) {
    Block *b = calloc(1, sizeof *b);
    char digits[24];
    snprintf(digits, sizeof digits, "%zu", len);
    field(b, ":status", status);
    field(b, "content-length", digits);
    const bool sent = headers(c, stream, b, len == 0);
    free(b);
    return sent && (len == 0 || data(c, stream, body, len, true));
}

static bool say(Conn *c, uint32_t stream, const char *format, ...) {
    char text[2048];
    va_list args;
    va_start(args, format);
    const int n = vsnprintf(text, sizeof text, format, args);
    va_end(args);
    return respond(c, stream, "200", text, (size_t)n);
}

static void goaway(Conn *c, uint32_t last, uint32_t code) {
    const uint8_t payload[8] = {(uint8_t)(last >> 24), (uint8_t)(last >> 16), (uint8_t)(last >> 8), (uint8_t)last, 0, 0, (uint8_t)(code >> 8), (uint8_t)code};
    frame(c, 8, H2_GOAWAY, 0, 0, payload, 8);
    happened(EV_GOAWAY);
}

/* `conn=N`, which connection it came on, with where it came among all requests in `x-asked`, and ` never` after it if what it waited for never came. */
static bool say_conn(Conn *c, uint32_t stream, const Since *since, bool came) {
    Block *b = calloc(1, sizeof *b);
    char text[64], digits[24], asked[24];
    const int n = snprintf(text, sizeof text, "conn=%d%s", c->number, came ? "" : " never");
    snprintf(digits, sizeof digits, "%d", n);
    snprintf(asked, sizeof asked, "%lld", (long long)since->asked);
    field(b, ":status", "200");
    field(b, "content-length", digits);
    field(b, "x-asked", asked);
    const bool sent = headers(c, stream, b, false);
    free(b);
    return sent && data(c, stream, text, (size_t)n, true);
}

/* A head that's all there is to an answer for now, with where its request came in `x-asked`, and a status of 504 if what it waited for never came. */
static bool head_only(Conn *c, uint32_t stream, const Since *since, bool came, bool end) {
    Block *b = calloc(1, sizeof *b);
    char asked[24];
    snprintf(asked, sizeof asked, "%lld", (long long)since->asked);
    field(b, ":status", came ? "200" : "504");
    if (end) field(b, "content-length", "0");
    field(b, "x-asked", asked);
    const bool sent = headers(c, stream, b, end);
    free(b);
    return sent;
}

/* Until the client has gone, for what never answers. */
static void hold(Conn *c) {
    while (!c->gone) pause_ms(10);
}

static void closing(Conn *c) {
    c->gone = true;
    shutdown(c->fd, SHUT_RDWR);
}

/* Holds back what's written next until `closing`, which sends it with the close, so that the client reads both at once, however long this thread is kept from
 * running in between. The kernel lets it go after 200 ms if the close hasn't come. */
static void corked(Conn *c) {
    const int on = 1;
    setsockopt(c->fd, IPPROTO_TCP, TCP_CORK, &on, sizeof on);
}

typedef struct Asked {
    Conn *c;
    Live *live;
    uint32_t stream;
    size_t received, head_size;
    char method[16], path[256], head[2048];
    char hash[65]; /* the SHA-256 of the body as it stood when this began, in hex */
    Since since;
} Asked;

/* Mutated responses, the same bytes for the same number, as a failure wants repeating. */
static void fuzz_answer(Conn *c, uint32_t stream, uint64_t n) {
    uint64_t state = n * 0x9E3779B97F4A7C15ull + 1;
    uint8_t wire[512];
    size_t len = 0;
    Block *b = calloc(1, sizeof *b);
    field(b, ":status", "200");
    field(b, "content-length", "5");
    field(b, "x-a", "b");
    sl_h2_write_head(wire, (uint32_t)b->len, H2_HEADERS, H2_END_HEADERS, stream);
    memcpy(wire + 9, b->bytes, b->len);
    len = 9 + b->len;
    free(b);
    if (n % 3 == 0) {
        sl_h2_write_head(wire + len, 8, H2_PING, 0, 0);
        memcpy(wire + len + 9, "12345678", 8);
        len += 17;
    }
    ended(c, stream);
    sl_h2_write_head(wire + len, 5, H2_DATA, H2_END_STREAM, stream);
    memcpy(wire + len + 9, "hello", 5);
    len += 14;
    const int changes = (int)(n % 5) + 1;
    for (int i = 0; i < changes; i++) {
        state ^= state << 13;
        state ^= state >> 7;
        state ^= state << 17;
        const size_t at = state % len;
        switch ((state >> 32) % 4) {
        case 0: wire[at] = (uint8_t)(state >> 40); break;
        case 1: wire[at] ^= (uint8_t)(1u << ((state >> 40) % 8)); break;
        case 2:
            memmove(wire + at, wire + at + 1, len - at - 1);
            if (len > 1) len--;
            break;
        case 3:
            if (len + 1 < sizeof wire) {
                memmove(wire + at + 1, wire + at, len - at);
                wire[at] = (uint8_t)(state >> 40);
                len++;
            }
            break;
        }
    }
    put(c, wire, len);
    pause_ms(30);
    closing(c);
}

static void counted(const char *method) {
    pthread_mutex_lock(&counts);
    if (strcmp(method, "GET") == 0) count_get++;
    if (strcmp(method, "POST") == 0) count_post++;
    if (strcmp(method, "PUT") == 0) count_put++;
    pthread_mutex_unlock(&counts);
}

/* No longer one of what's open, just before its answer ends, as that's when a client will think so. */
static void uncount(Conn *c, uint32_t stream) {
    pthread_mutex_lock(&c->state);
    Slot *s = slot_of(c, stream);
    if (s && s->counted) {
        s->counted = false;
        c->open--;
    }
    pthread_mutex_unlock(&c->state);
}

/* A stream whose end, or reset, is about to be written: no longer one of what's open, and its slot free, so that a stream the client starts once it has the
 * end finds one. Whatever goes on answering it has nothing more to send on it, and what the client still sends for it is taken as for a stream that's gone.
 * Every write that ends a stream comes after this. */
static void ended(Conn *c, uint32_t stream) {
    pthread_mutex_lock(&c->state);
    Slot *s = slot_of(c, stream);
    if (s) {
        if (s->counted) c->open--;
        s->counted = false;
        s->id = 0;
        s->live = NULL; /* its answer's, which frees it */
        pthread_cond_broadcast(&c->changed);
    }
    pthread_mutex_unlock(&c->state);
}

static void answer(Conn *c, uint32_t stream, const char *method, const char *path, const char *head, size_t head_size, size_t received, const char *hash, const Since *since) {
    Block *b = calloc(1, sizeof *b);
    long long n = 0;
    int limit = 0, then = 2;
    char when[16] = "", later[16] = "", last[16] = ""; /* how long it waits, as `wait_as` reads it */
    char text[512];
    static char block[1 << 16];
    if (strncmp(path, "/count/", 7) == 0) counted(method);

    if (strcmp(path, "/ok") == 0) {
        respond(c, stream, "200", "hi", 2);
    } else if (strcmp(path, "/echo-head") == 0) {
        respond(c, stream, "200", head, strlen(head));
    } else if (strcmp(path, "/head-size") == 0) {
        say(c, stream, "%zu", head_size);
    } else if (strcmp(path, "/echo-size") == 0) {
        say(c, stream, "%zu", received);
    } else if (strcmp(path, "/echo-hash") == 0) {
        /* How much body came, its SHA-256, and whether the request said how long it would be. */
        say(c, stream, "%zu %s %s", received, hash, strstr(head, "\ncontent-length: ") ? "length" : "no length");
    } else if (sscanf(path, "/rst-mid/%lld", &n) == 1) {
        /* Asked for once some of a body has come: the stream is reset under the rest of it. */
        frame_u32(c, H2_RST_STREAM, stream, (uint32_t)n);
    } else if (strcmp(path, "/where") == 0) {
        say(c, stream, "conn=%d stream=%u", c->number, stream);
    } else if (strcmp(path, "/counts") == 0) {
        pthread_mutex_lock(&counts);
        const int len = snprintf(text, sizeof text, "GET=%d POST=%d PUT=%d conns=%d resets=%d peak=%d over=%d", count_get, count_post, count_put, count_conns, count_resets, count_peak, count_over);
        count_get = count_post = count_put = count_conns = count_resets = count_peak = count_over = count_once = 0;
        stalled_one = false;
        pthread_mutex_unlock(&counts);
        respond(c, stream, "200", text, (size_t)len);
    } else if (sscanf(path, "/slow/%15[^/]", when) == 1) {
        const bool came = wait_as(when, since);
        uncount(c, stream);
        say_conn(c, stream, since, came);
    } else if (sscanf(path, "/close-after/%15[^/]", when) == 1) {
        wait_as(when, since);
        closing(c);
    } else if (sscanf(path, "/goaway-after/%15[^/]/%15[^/]", when, later) >= 1) {
        /* A GOAWAY that lets every stream the client has opened finish, and this one does, 400 ms later unless it says otherwise. */
        bool came = wait_as(when, since);
        pthread_mutex_lock(&c->state);
        const uint32_t last = c->last_stream;
        pthread_mutex_unlock(&c->state);
        goaway(c, last, H2_NO_ERROR);
        came = wait_as(later[0] ? later : "400", since) && came;
        uncount(c, stream);
        say_conn(c, stream, since, came);
    } else if (sscanf(path, "/streams-later/%15[^/]/%d/%15[^/]", when, &limit, later) >= 2 || sscanf(path, "/streams-then-close/%15[^/]/%d", when, &limit) == 2 ||
               sscanf(path, "/streams-then-goaway/%15[^/]/%d", when, &limit) == 2) {
        /* SETTINGS with another limit on streams, which holds once the client has acknowledged it, and then the answer, 400 ms later unless it says
         * otherwise. The second closes the connection 300 ms after that, and the third says GOAWAY then and leaves it open. */
        bool came = wait_as(when, since);
        limit_coming(c, limit);
        uint8_t setting[6];
        sl_h2_write_setting(setting, H2_SET_MAX_STREAMS, (uint32_t)limit);
        frame(c, 6, H2_SETTINGS, 0, 0, setting, 6);
        came = wait_as(later[0] ? later : "400", since) && came;
        uncount(c, stream);
        say_conn(c, stream, since, came);
        if (strncmp(path, "/streams-then-close/", 20) == 0) {
            pause_ms(300);
            closing(c);
        }
        if (strncmp(path, "/streams-then-goaway/", 21) == 0) {
            pause_ms(300);
            pthread_mutex_lock(&c->state);
            const uint32_t last = c->last_stream;
            pthread_mutex_unlock(&c->state);
            goaway(c, last, H2_NO_ERROR);
        }
    } else if (sscanf(path, "/lower-end-close/%15[^/]/%d", when, &limit) == 2) {
        /* A limit of `limit` at once, and then the end of this stream and the connection closed, which come together. */
        limit_coming(c, limit);
        uint8_t setting[6];
        sl_h2_write_setting(setting, H2_SET_MAX_STREAMS, (uint32_t)limit);
        frame(c, 6, H2_SETTINGS, 0, 0, setting, 6);
        const bool came = wait_as(when, since);
        uncount(c, stream);
        corked(c);
        head_only(c, stream, since, came, true);
        closing(c);
    } else if (sscanf(path, "/raise-lower/%15[^/]/%d/%d/%15[^/]", when, &limit, &then, later) >= 3 || sscanf(path, "/raise-lower/%15[^/]/%d", when, &limit) == 2) {
        /* SETTINGS raising the limit to `limit` and then SETTINGS putting it at `then`, 2 unless it's said, in one write, and the answer 400 ms after, or as `later` says. */
        bool came = wait_as(when, since);
        limit_coming(c, limit);
        limit_coming(c, then);
        uint8_t both[30];
        sl_h2_write_head(both, 6, H2_SETTINGS, 0, 0);
        sl_h2_write_setting(both + H2_FRAME_HEAD, H2_SET_MAX_STREAMS, (uint32_t)limit);
        sl_h2_write_head(both + 15, 6, H2_SETTINGS, 0, 0);
        sl_h2_write_setting(both + 15 + H2_FRAME_HEAD, H2_SET_MAX_STREAMS, (uint32_t)then);
        put(c, both, sizeof both);
        came = wait_as(later[0] ? later : "400", since) && came;
        uncount(c, stream);
        say_conn(c, stream, since, came);
    } else if (sscanf(path, "/head-end-lower/%15[^/]/%d", when, &limit) == 2) {
        /* The head at once, and then the end and SETTINGS with a limit of `limit`, in one write. Its body is `done`, or `late` if what it waited for never
         * came. */
        if (head_only(c, stream, since, true, false)) {
            const bool came = wait_as(when, since);
            ended(c, stream);
            limit_coming(c, limit);
            uint8_t wire[64];
            sl_h2_write_head(wire, 4, H2_DATA, H2_END_STREAM, stream);
            memcpy(wire + H2_FRAME_HEAD, came ? "done" : "late", 4);
            sl_h2_write_head(wire + 13, 6, H2_SETTINGS, 0, 0);
            sl_h2_write_setting(wire + 13 + H2_FRAME_HEAD, H2_SET_MAX_STREAMS, (uint32_t)limit);
            put(c, wire, 28);
        }
    } else if (sscanf(path, "/head-then-end/%15[^/]", when) == 1) {
        /* The head at once, and the end later, `done`, or `late` if what it waited for never came. */
        if (head_only(c, stream, since, true, false)) {
            const bool came = wait_as(when, since);
            uncount(c, stream);
            data(c, stream, came ? "done" : "late", 4, true);
        }
    } else if (strcmp(path, "/events") == 0 || sscanf(path, "/events-later/%15[^/]", when) == 1) {
        /* An event stream that never ends, as long as the client stays, its head and first event at once or once `when` says. */
        if (when[0]) wait_as(when, since);
        field(b, ":status", "200");
        field(b, "content-type", "text/event-stream");
        if (headers(c, stream, b, false) && data(c, stream, "data: hi\n\n", 10, false)) {
            while (!c->gone && slot_of(c, stream)) pause_ms(10);
        }
    } else if (sscanf(path, "/events-zero-close/%15[^/]", when) == 1) {
        /* An event stream with one event, then a limit of no streams at all, and once `when` says, the connection closed, whether or not the stream is
         * still there. */
        field(b, ":status", "200");
        field(b, "content-type", "text/event-stream");
        if (headers(c, stream, b, false) && data(c, stream, "data: hi\n\n", 10, false)) {
            limit_coming(c, 0);
            uint8_t setting[6];
            sl_h2_write_setting(setting, H2_SET_MAX_STREAMS, 0);
            frame(c, 6, H2_SETTINGS, 0, 0, setting, 6);
            wait_as(when, since);
            uncount(c, stream);
            closing(c);
        }
    } else if (sscanf(path, "/events-end/%15[^/]", when) == 1) {
        /* An event stream with one event, which ends later. */
        field(b, ":status", "200");
        field(b, "content-type", "text/event-stream");
        if (headers(c, stream, b, false) && data(c, stream, "data: hi\n\n", 10, false)) {
            wait_as(when, since);
            uncount(c, stream);
            if (data(c, stream, "", 0, true)) happened(EV_ENDED);
        }
    } else if (sscanf(path, "/zero-then/%15[^/]/%d/%15[^/]/%15[^/]", when, &limit, later, last) >= 2) {
        /* A limit of none after a while, and after as long again, or as `later` says, `limit`, each holding once the client has acknowledged it; then
         * the answer, 100 ms later unless `last` says otherwise. */
        bool came = true;
        for (int step = 0; step < 2; step++) {
            came = wait_as(step == 0 || !later[0] ? when : later, since) && came;
            const int now = step == 0 ? 0 : limit;
            limit_coming(c, now);
            uint8_t setting[6];
            sl_h2_write_setting(setting, H2_SET_MAX_STREAMS, (uint32_t)now);
            frame(c, 6, H2_SETTINGS, 0, 0, setting, 6);
        }
        came = wait_as(last[0] ? last : "100", since) && came;
        uncount(c, stream);
        say_conn(c, stream, since, came);
    } else if (sscanf(path, "/end-then-lower/%15[^/]/%d", when, &limit) == 2) {
        /* The end of this stream and SETTINGS with another limit, in one write, so the client reads both at once. A status of 504 says what it waited for
         * never came. */
        const bool came = wait_as(when, since);
        ended(c, stream);
        limit_coming(c, limit);
        field(b, ":status", came ? "200" : "504");
        field(b, "content-length", "0");
        uint8_t wire[256];
        sl_h2_write_head(wire, (uint32_t)b->len, H2_HEADERS, H2_END_HEADERS | H2_END_STREAM, stream);
        memcpy(wire + H2_FRAME_HEAD, b->bytes, b->len);
        size_t len = H2_FRAME_HEAD + b->len;
        sl_h2_write_head(wire + len, 6, H2_SETTINGS, 0, 0);
        sl_h2_write_setting(wire + len + H2_FRAME_HEAD, H2_SET_MAX_STREAMS, (uint32_t)limit);
        put(c, wire, len + H2_FRAME_HEAD + 6);
    } else if (sscanf(path, "/length-n/%lld", &n) == 1) {
        snprintf(text, sizeof text, "%lld", n);
        field(b, ":status", "200");
        field(b, "content-length", text);
        bool going = headers(c, stream, b, n == 0);
        memset(block, 'x', sizeof block);
        while (going && n > 0) {
            const size_t now = n < (long long)sizeof block ? (size_t)n : sizeof block;
            n -= (long long)now;
            going = data(c, stream, block, now, n == 0);
        }
    } else if (sscanf(path, "/no-length-n/%lld", &n) == 1) {
        field(b, ":status", "200");
        headers(c, stream, b, false);
        memset(block, 'x', sizeof block);
        data(c, stream, block, (size_t)n, true);
    } else if (strcmp(path, "/trailers") == 0) {
        field(b, ":status", "200");
        headers(c, stream, b, false);
        data(c, stream, "body", 4, false);
        b->len = 0;
        field(b, "x-checksum", "abc");
        headers(c, stream, b, true);
    } else if (strcmp(path, "/interim") == 0) {
        field(b, ":status", "100");
        headers(c, stream, b, false);
        b->len = 0;
        field(b, ":status", "103");
        field(b, "link", "</x>; rel=preload");
        headers(c, stream, b, false);
        respond(c, stream, "200", "ok", 2);
    } else if (strcmp(path, "/padded") == 0) {
        /* HEADERS with padding and a priority, and DATA that's mostly padding. */
        uint8_t padded[256] = {7, 0, 0, 0, 0, 16};
        field(b, ":status", "200");
        field(b, "content-length", "4");
        memcpy(padded + 6, b->bytes, b->len);
        frame(c, (uint32_t)(6 + b->len + 7), H2_HEADERS, H2_END_HEADERS | H2_PADDED | H2_HAS_PRIORITY, stream, padded, 6 + b->len + 7);
        uint8_t body[64] = {40, 'd', 'a', 't', 'a'};
        frame(c, 45, H2_DATA, H2_PADDED, stream, body, 45);
        uint8_t only_padding[8] = {7};
        ended(c, stream);
        frame(c, 8, H2_DATA, H2_PADDED | H2_END_STREAM, stream, only_padding, 8);
    } else if (strcmp(path, "/continued") == 0) {
        field(b, ":status", "200");
        field(b, "x-one", "1");
        field(b, "content-length", "2");
        field(b, "x-two", "2");
        uint8_t all[512];
        size_t len = 0;
        const size_t cut[] = {0, 3, 3, 11, b->len};
        for (int i = 0; i < 4; i++) {
            sl_h2_write_head(all + len, (uint32_t)(cut[i + 1] - cut[i]), i == 0 ? H2_HEADERS : H2_CONTINUATION, i == 3 ? H2_END_HEADERS : 0, stream);
            memcpy(all + len + 9, b->bytes + cut[i], cut[i + 1] - cut[i]);
            len += 9 + cut[i + 1] - cut[i];
        }
        put(c, all, len);
        data(c, stream, "ok", 2, true);
    } else if (strcmp(path, "/ignored-frames") == 0) {
        frame(c, 5, H2_PRIORITY, 0, stream, "\0\0\0\0\x10", 5);
        frame(c, 5, H2_PRIORITY, 0, stream + 100, "\0\0\0\0\x10", 5);
        frame(c, 3, 0x42, 0xff, stream, "???", 3);
        frame(c, 3, 0x43, 0, 0, "???", 3);
        respond(c, stream, "200", "ok", 2);
    } else if (strcmp(path, "/ping") == 0) {
        pthread_mutex_lock(&c->state);
        const int before = c->pings_acked;
        pthread_mutex_unlock(&c->state);
        frame(c, 8, H2_PING, 0, 0, "sloppy!!", 8);
        int after = before;
        for (int i = 0; i < 200 && after == before; i++) {
            pause_ms(5);
            pthread_mutex_lock(&c->state);
            after = c->pings_acked;
            pthread_mutex_unlock(&c->state);
        }
        respond(c, stream, "200", after > before ? "acked" : "never", 5);
    } else if (strcmp(path, "/head") == 0) {
        field(b, ":status", "200");
        field(b, "content-length", "5");
        headers(c, stream, b, true);
    } else if (strcmp(path, "/head-with-body") == 0) {
        field(b, ":status", "200");
        headers(c, stream, b, false);
        data(c, stream, "BODY", 4, true);
    } else if (strcmp(path, "/no-content-body") == 0) {
        field(b, ":status", "204");
        headers(c, stream, b, false);
        data(c, stream, "BODY", 4, true);
    } else if (strcmp(path, "/two-cookies") == 0) {
        field(b, ":status", "200");
        field(b, "set-cookie", "a=1");
        field(b, "set-cookie", "b=2");
        headers(c, stream, b, true);
    } else if (sscanf(path, "/head-exact/%lld", &n) == 1) {
        /* A head that counts for exactly that many bytes: each field as its name, its value and 32 more, as RFC 9113 counts a header list. */
        field(b, ":status", "200");
        field(b, "content-length", "0");
        const long long rest = n - (7 + 3 + 32) - (14 + 1 + 32) - (1 + 32);
        char *value = malloc((size_t)(rest > 0 ? rest : 1));
        memset(value, 'y', (size_t)(rest > 0 ? rest : 0));
        field_n(b, "x", value, (size_t)(rest > 0 ? rest : 0));
        free(value);
        uint8_t *all = malloc(b->len + 9 * 16);
        size_t len = 0, at = 0;
        while (at < b->len) {
            const size_t piece = b->len - at < 16384 ? b->len - at : 16384;
            sl_h2_write_head(all + len, (uint32_t)piece, at == 0 ? H2_HEADERS : H2_CONTINUATION, (at + piece == b->len ? H2_END_HEADERS : 0) | (at == 0 ? H2_END_STREAM : 0), stream);
            memcpy(all + len + 9, b->bytes + at, piece);
            len += 9 + piece;
            at += piece;
        }
        ended(c, stream);
        put(c, all, len);
        free(all);
    } else if (strcmp(path, "/upper-header") == 0) {
        field(b, ":status", "200");
        field(b, "X-Upper", "1");
        headers(c, stream, b, true);
    } else if (strcmp(path, "/connection-header") == 0) {
        field(b, ":status", "200");
        field(b, "connection", "close");
        headers(c, stream, b, true);
    } else if (strcmp(path, "/transfer-encoding") == 0) {
        field(b, ":status", "200");
        field(b, "transfer-encoding", "chunked");
        headers(c, stream, b, true);
    } else if (strcmp(path, "/status-late") == 0) {
        field(b, "x-first", "1");
        field(b, ":status", "200");
        headers(c, stream, b, true);
    } else if (strcmp(path, "/no-status") == 0) {
        field(b, "x-first", "1");
        headers(c, stream, b, true);
    } else if (strcmp(path, "/two-status") == 0) {
        field(b, ":status", "200");
        field(b, ":status", "500");
        headers(c, stream, b, true);
    } else if (strcmp(path, "/bad-status") == 0) {
        field(b, ":status", "20x");
        headers(c, stream, b, true);
    } else if (strcmp(path, "/status-low") == 0) {
        field(b, ":status", "099");
        headers(c, stream, b, true);
    } else if (strcmp(path, "/status-101") == 0) {
        field(b, ":status", "101");
        headers(c, stream, b, false);
        hold(c);
    } else if (strcmp(path, "/pseudo-other") == 0) {
        field(b, ":status", "200");
        field(b, ":path", "/");
        headers(c, stream, b, true);
    } else if (strcmp(path, "/value-newline") == 0) {
        field(b, ":status", "200");
        field(b, "x", "a\r\ninjected: yes");
        headers(c, stream, b, true);
    } else if (strcmp(path, "/value-nul") == 0) {
        field(b, ":status", "200");
        field_n(b, "x", "a\0b", 3);
        headers(c, stream, b, true);
    } else if (strcmp(path, "/value-space") == 0) {
        field(b, ":status", "200");
        field(b, "x", " a");
        headers(c, stream, b, true);
    } else if (strcmp(path, "/name-colon") == 0) {
        field(b, ":status", "200");
        field(b, "a:b", "c");
        headers(c, stream, b, true);
    } else if (strcmp(path, "/cl-short") == 0) {
        field(b, ":status", "200");
        field(b, "content-length", "10");
        headers(c, stream, b, false);
        data(c, stream, "abc", 3, true);
    } else if (strcmp(path, "/cl-short-no-body") == 0) {
        field(b, ":status", "200");
        field(b, "content-length", "10");
        headers(c, stream, b, true);
    } else if (strcmp(path, "/cl-long") == 0) {
        field(b, ":status", "200");
        field(b, "content-length", "2");
        headers(c, stream, b, false);
        data(c, stream, "hiEXTRA", 7, true);
    } else if (strcmp(path, "/cl-two") == 0) {
        field(b, ":status", "200");
        field(b, "content-length", "2");
        field(b, "content-length", "3");
        headers(c, stream, b, false);
        data(c, stream, "hiX", 3, true);
    } else if (strcmp(path, "/cl-bad") == 0) {
        field(b, ":status", "200");
        field(b, "content-length", "+2");
        headers(c, stream, b, false);
        data(c, stream, "hi", 2, true);
    } else if (strcmp(path, "/big-length") == 0) {
        field(b, ":status", "200");
        field(b, "content-length", "1000000000");
        headers(c, stream, b, false);
        hold(c);
    } else if (strcmp(path, "/data-first") == 0) {
        frame(c, 2, H2_DATA, 0, stream, "hi", 2);
        hold(c);
    } else if (strcmp(path, "/headers-twice") == 0) {
        field(b, ":status", "200");
        headers(c, stream, b, false);
        b->len = 0;
        field(b, "x-again", "1");
        headers(c, stream, b, false);
        hold(c);
    } else if (strcmp(path, "/trailers-pseudo") == 0) {
        field(b, ":status", "200");
        headers(c, stream, b, false);
        headers(c, stream, b, true);
    } else if (strcmp(path, "/interim-endless") == 0) {
        field(b, ":status", "100");
        while (headers(c, stream, b, false) && slot_of(c, stream)) pause_ms(1);
    } else if (strcmp(path, "/interim-end") == 0) {
        field(b, ":status", "100");
        headers(c, stream, b, true);
    } else if (strcmp(path, "/window-zero-stream") == 0) {
        frame_u32(c, H2_WINDOW_UPDATE, stream, 0);
        hold(c);
    } else if (strcmp(path, "/window-overflow-stream") == 0) {
        frame_u32(c, H2_WINDOW_UPDATE, stream, 0x7fffffff);
        hold(c);
    } else if (sscanf(path, "/rst/%lld", &n) == 1) {
        frame_u32(c, H2_RST_STREAM, stream, (uint32_t)n);
    } else if (strcmp(path, "/rst-after-head") == 0) {
        field(b, ":status", "200");
        field(b, "content-length", "10");
        headers(c, stream, b, false);
        data(c, stream, "abc", 3, false);
        frame_u32(c, H2_RST_STREAM, stream, H2_INTERNAL_ERROR);
    } else if (strcmp(path, "/refused-after-head") == 0) {
        field(b, ":status", "200");
        headers(c, stream, b, false);
        frame_u32(c, H2_RST_STREAM, stream, H2_REFUSED_STREAM);
    } else if (strcmp(path, "/count/refused-once") == 0 || strcmp(path, "/count/goaway-unprocessed") == 0) {
        pthread_mutex_lock(&counts);
        const int seen = count_once++;
        pthread_mutex_unlock(&counts);
        if (seen > 0) {
            say(c, stream, "conn=%d", c->number);
        } else if (path[7] == 'r') {
            frame_u32(c, H2_RST_STREAM, stream, H2_REFUSED_STREAM);
        } else {
            /* Everything below this stream was looked at, and this one wasn't. */
            goaway(c, stream >= 3 ? stream - 2 : 0, H2_NO_ERROR);
            pause_ms(50);
            closing(c);
        }
    } else if (sscanf(path, "/refused-once-after/%15[^/]", when) == 1) {
        /* The first since `/counts` is turned away as never looked at, once `when` says, and the rest are answered 100 ms in. */
        pthread_mutex_lock(&counts);
        const int seen = count_once++;
        pthread_mutex_unlock(&counts);
        if (seen > 0) {
            pause_ms(100);
            uncount(c, stream);
            say_conn(c, stream, since, true);
        } else {
            wait_as(when, since);
            uncount(c, stream);
            frame_u32(c, H2_RST_STREAM, stream, H2_REFUSED_STREAM);
        }
    } else if (sscanf(path, "/few-limit/%d", &limit) == 1) {
        /* How many streams each `few` connection made from now on allows; those there already keep theirs. */
        atomic_store(&few_limit, limit);
        say(c, stream, "%d", limit);
    } else if (sscanf(path, "/few-refuse/%d", &limit) == 1) {
        atomic_store(&few_refusals, limit);
        say(c, stream, "%d", limit);
    } else if (sscanf(path, "/head-then-close/%15[^/]/%15[^/]", when, later) >= 1) {
        /* The head at once, and later the end of this stream and the connection closed, which come together. With `later`, the end comes alone, the
         * connection answers nothing that comes after it, and it closes once `later` has come. */
        field(b, ":status", "200");
        if (headers(c, stream, b, false)) {
            wait_as(when, since);
            ended(c, stream);
            uint8_t wire[H2_FRAME_HEAD + 4];
            sl_h2_write_head(wire, 4, H2_DATA, H2_END_STREAM, stream);
            memcpy(wire + H2_FRAME_HEAD, "done", 4);
            if (later[0]) {
                c->mute = true;
            } else {
                corked(c);
            }
            put(c, wire, sizeof wire);
            if (later[0]) wait_as(later, since);
            closing(c);
        }
    } else if (strcmp(path, "/goaway-few") == 0) {
        /* A GOAWAY that lets every stream finish, to each `few` connection there is now. */
        int told = 0;
        pthread_mutex_lock(&counts);
        for (int i = 0; i < few_count; i++) {
            Conn *other = few_conns[i];
            if (other->gone) continue;
            pthread_mutex_lock(&other->state);
            const uint32_t last = other->last_stream;
            pthread_mutex_unlock(&other->state);
            goaway(other, last, H2_NO_ERROR);
            told++;
        }
        pthread_mutex_unlock(&counts);
        say(c, stream, "told %d", told);
    } else if (sscanf(path, "/raise-at-gate/%d", &limit) == 1) {
        /* Begun as soon as it's asked, as what it's sent is still coming: once the gate opens, SETTINGS with another limit on streams for this connection, and
         * the answer once the client has sent all of it. */
        const bool came = wait_as("g0", since);
        limit_coming(c, limit);
        uint8_t setting[6];
        sl_h2_write_setting(setting, H2_SET_MAX_STREAMS, (uint32_t)limit);
        frame(c, 6, H2_SETTINGS, 0, 0, setting, 6);
        for (int waited = 0; waited < 1000; waited++) {
            pthread_mutex_lock(&c->state);
            const Slot *s = slot_of(c, stream);
            const bool all_in = !s || s->ended;
            pthread_mutex_unlock(&c->state);
            if (all_in || c->gone) break;
            pause_ms(10);
        }
        say_conn(c, stream, since, came);
    } else if (strcmp(path, "/ping-few") == 0) {
        /* A PING to each `few` connection there is now, which only a client reading that connection acknowledges, in `heard`. */
        int told = 0;
        pthread_mutex_lock(&counts);
        for (int i = 0; i < few_count; i++) {
            Conn *other = few_conns[i];
            if (other->gone) continue;
            frame(other, 8, H2_PING, 0, 0, "inline?!", 8);
            told++;
        }
        pthread_mutex_unlock(&counts);
        say(c, stream, "told %d", told);
    } else if (strcmp(path, "/count/goaway-mid-once") == 0) {
        say(c, stream, "%zu", received);
    } else if (strcmp(path, "/count/refused-always") == 0) {
        frame_u32(c, H2_RST_STREAM, stream, H2_REFUSED_STREAM);
    } else if (strcmp(path, "/count/goaway-processed") == 0) {
        /* It says it's looked at this one, and goes without an answer. */
        goaway(c, stream, H2_INTERNAL_ERROR);
        pause_ms(20);
        closing(c);
    } else if (strcmp(path, "/count/close-now") == 0) {
        closing(c);
    } else if (strcmp(path, "/count/close-on-second") == 0) {
        if (stream > 1) {
            closing(c);
        } else {
            respond(c, stream, "200", "hi", 2);
        }
    } else if (strcmp(path, "/goaway-then-finish") == 0) {
        goaway(c, stream, H2_NO_ERROR);
        pause_ms(30);
        say(c, stream, "conn=%d", c->number);
    } else if (strcmp(path, "/goaway-up") == 0) {
        goaway(c, stream, H2_NO_ERROR);
        goaway(c, stream + 2, H2_NO_ERROR);
        hold(c);
    } else if (strcmp(path, "/goaway-code") == 0) {
        field(b, ":status", "200");
        field(b, "content-length", "10");
        headers(c, stream, b, false);
        goaway(c, stream >= 3 ? stream - 2 : 0, H2_ENHANCE_YOUR_CALM);
        hold(c);
    } else if (strcmp(path, "/frame-too-big") == 0) {
        memset(block, 'x', 16385);
        field(b, ":status", "200");
        headers(c, stream, b, false);
        frame(c, 16385, H2_DATA, 0, stream, block, 16385);
        hold(c);
    } else if (strcmp(path, "/frame-says-huge") == 0) {
        /* Only its head, which says there are 16 MiB to come. */
        frame(c, 0xffffff, H2_DATA, 0, stream, NULL, 0);
        hold(c);
    } else if (strcmp(path, "/window-overflow") == 0) {
        frame_u32(c, H2_WINDOW_UPDATE, 0, 0x7fffffff);
        hold(c);
    } else if (strcmp(path, "/window-zero") == 0) {
        frame_u32(c, H2_WINDOW_UPDATE, 0, 0);
        hold(c);
    } else if (strcmp(path, "/settings-window-overflow") == 0) {
        uint8_t setting[6];
        sl_h2_write_setting(setting, H2_SET_WINDOW, 0x80000000u);
        frame(c, 6, H2_SETTINGS, 0, 0, setting, 6);
        hold(c);
    } else if (strcmp(path, "/settings-bad-size") == 0) {
        frame(c, 5, H2_SETTINGS, 0, 0, "12345", 5);
        hold(c);
    } else if (strcmp(path, "/settings-push") == 0) {
        /* Which only a client can turn on. */
        uint8_t setting[6];
        sl_h2_write_setting(setting, H2_SET_ENABLE_PUSH, 1);
        frame(c, 6, H2_SETTINGS, 0, 0, setting, 6);
        hold(c);
    } else if (strcmp(path, "/pings-apart") == 0) {
        /* More PINGs than a flood is, but in three bursts a second apart, as a long stream's keepalives are, and then the answer. */
        for (int burst = 0; burst < 3; burst++) {
            if (burst > 0) pause_ms(1100);
            for (int i = 0; i < 400; i++) frame(c, 8, H2_PING, 0, 0, "12345678", 8);
        }
        respond(c, stream, "200", "hi", 2);
    } else if (strcmp(path, "/hpack-bad-index") == 0) {
        b->bytes[b->len++] = 0xff;
        b->bytes[b->len++] = 0x7f;
        headers(c, stream, b, true);
        hold(c);
    } else if (strcmp(path, "/hpack-zero-index") == 0) {
        b->bytes[b->len++] = 0x80;
        headers(c, stream, b, true);
        hold(c);
    } else if (strcmp(path, "/hpack-table-grow") == 0) {
        /* A table of a megabyte, where 4 KiB was allowed. */
        number(b, 0x20, 5, 1 << 20);
        field(b, ":status", "200");
        headers(c, stream, b, true);
        hold(c);
    } else if (strcmp(path, "/hpack-bomb") == 0) {
        /* One entry of nearly 4 KiB, remembered, and then pointed at 4,000 times: 4 KiB on the wire for 16 MiB of headers. */
        field(b, ":status", "200");
        b->bytes[b->len++] = 0x40;
        number(b, 0, 7, 1);
        b->bytes[b->len++] = 'x';
        number(b, 0, 7, 4000);
        memset(b->bytes + b->len, 'y', 4000);
        b->len += 4000;
        memset(b->bytes + b->len, 0xbe, 4000);
        b->len += 4000;
        headers(c, stream, b, true);
    } else if (strcmp(path, "/continuation-flood") == 0) {
        field(b, ":status", "200");
        frame(c, (uint32_t)b->len, H2_HEADERS, 0, stream, b->bytes, b->len);
        b->len = 0;
        for (int i = 0; i < 300; i++) field(b, "x-junk", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
        while (frame(c, (uint32_t)b->len, H2_CONTINUATION, 0, stream, b->bytes, b->len)) {}
    } else if (strcmp(path, "/continuation-empty-flood") == 0) {
        field(b, ":status", "200");
        frame(c, (uint32_t)b->len, H2_HEADERS, 0, stream, b->bytes, b->len);
        while (frame(c, 0, H2_CONTINUATION, 0, stream, NULL, 0)) {}
    } else if (strcmp(path, "/continuation-interrupted") == 0) {
        field(b, ":status", "200");
        frame(c, (uint32_t)b->len, H2_HEADERS, 0, stream, b->bytes, b->len);
        frame(c, 8, H2_PING, 0, 0, "12345678", 8);
        hold(c);
    } else if (strcmp(path, "/continuation-alone") == 0) {
        frame(c, 0, H2_CONTINUATION, H2_END_HEADERS, stream, NULL, 0);
        hold(c);
    } else if (strcmp(path, "/ping-flood") == 0) {
        while (frame(c, 8, H2_PING, 0, 0, "12345678", 8)) {}
    } else if (strcmp(path, "/settings-flood") == 0) {
        while (frame(c, 0, H2_SETTINGS, 0, 0, NULL, 0)) {}
    } else if (strcmp(path, "/rst-flood") == 0) {
        /* For a stream that's long over, each of which does nothing. */
        while (stream > 1 && frame_u32(c, H2_RST_STREAM, 1, H2_CANCEL)) {}
    } else if (strcmp(path, "/empty-data-flood") == 0) {
        field(b, ":status", "200");
        headers(c, stream, b, false);
        while (frame(c, 0, H2_DATA, 0, stream, NULL, 0)) {}
    } else if (strcmp(path, "/unknown-flood") == 0) {
        while (frame(c, 4, 0x55, 0, 0, "junk", 4)) {}
    } else if (strcmp(path, "/window-flood") == 0) {
        while (frame_u32(c, H2_WINDOW_UPDATE, stream, 1)) {}
    } else if (strcmp(path, "/unopened-stream") == 0) {
        frame(c, 2, H2_DATA, 0, stream + 100, "hi", 2);
        hold(c);
    } else if (strcmp(path, "/even-stream") == 0) {
        field(b, ":status", "200");
        headers(c, 2, b, true);
        hold(c);
    } else if (strcmp(path, "/push") == 0) {
        uint8_t promise[64] = {0, 0, 0, 2};
        field(b, ":method", "GET");
        memcpy(promise + 4, b->bytes, b->len);
        frame(c, (uint32_t)(4 + b->len), H2_PUSH_PROMISE, H2_END_HEADERS, stream, promise, 4 + b->len);
        hold(c);
    } else if (strcmp(path, "/data-on-zero") == 0) {
        frame(c, 2, H2_DATA, 0, 0, "hi", 2);
        hold(c);
    } else if (strcmp(path, "/padding-too-long") == 0) {
        field(b, ":status", "200");
        headers(c, stream, b, false);
        uint8_t body[4] = {9, 'a', 'b', 'c'};
        frame(c, 4, H2_DATA, H2_PADDED, stream, body, 4);
        hold(c);
    } else if (strcmp(path, "/past-stream-window") == 0) {
        /* More than the stream's window, whatever the client says it is, in frames that are each fine. */
        field(b, ":status", "200");
        headers(c, stream, b, false);
        memset(block, 'x', 16384);
        for (int i = 0; i < 80 && frame(c, 16384, H2_DATA, 0, stream, block, 16384); i++) {}
        hold(c);
    } else if (strcmp(path, "/hold") == 0 || strcmp(path, "/no-read") == 0) {
        hold(c);
    } else if (strcmp(path, "/hold-after-head") == 0) {
        head_only(c, stream, since, true, false);
        hold(c);
    } else if (strcmp(path, "/hold-after-head-ping") == 0) {
        /* And a PING after the head, whose acknowledgement, counted in `heard`, says the client has read the head, as it reads in order. */
        head_only(c, stream, since, true, false);
        frame(c, 8, H2_PING, 0, 0, "headping", 8);
        hold(c);
    } else if (strcmp(path, "/events-drip") == 0) {
        /* An event stream with an event every 20 ms, as long as the client stays. */
        field(b, ":status", "200");
        field(b, "content-type", "text/event-stream");
        bool going = headers(c, stream, b, false);
        while (going) {
            going = data(c, stream, "data: x\n\n", 9, false);
            pause_ms(20);
        }
    } else if (strcmp(path, "/drip") == 0) {
        field(b, ":status", "200");
        headers(c, stream, b, false);
        while (data(c, stream, "x", 1, false)) pause_ms(20);
    } else if (sscanf(path, "/flood-closed/%lld", &n) == 1) {
        /* That many one-byte DATA frames for the streams the client has reset on this connection, more than any window of theirs allowed, many to a write. */
        pthread_mutex_lock(&c->state);
        uint32_t ids[16];
        const int count = c->reset_count;
        memcpy(ids, c->reset_ids, sizeof ids);
        pthread_mutex_unlock(&c->state);
        bool going = count > 0;
        enum { ROOM = 1 << 16 };
        uint8_t *many = malloc(ROOM);
        size_t at = 0;
        for (long long i = 0; going && i < n; i++) {
            sl_h2_write_head(many + at, 1, H2_DATA, 0, ids[i % count]);
            many[at + H2_FRAME_HEAD] = 'f';
            at += H2_FRAME_HEAD + 1;
            if (at + H2_FRAME_HEAD + 1 > ROOM || i == n - 1) {
                going = put(c, many, at);
                at = 0;
            }
        }
        free(many);
        if (going) say(c, stream, "done");
    } else if (strcmp(path, "/tiny-frames") == 0) {
        /* A byte a frame, as fast as the windows allow, until the stream's reset, so that thousands are on their way when the client lets go. */
        field(b, ":status", "200");
        bool going = headers(c, stream, b, false);
        for (int i = 0; going && i < 1000000; i++) going = data(c, stream, "t", 1, false);
    } else if (strcmp(path, "/early-answer") == 0) {
        respond(c, stream, "413", "no", 2);
    } else if (strcmp(path, "/early-answer-deaf") == 0) {
        /* Once two have asked this on a connection, nothing more is read from it, and each is turned down a moment later. */
        pause_ms(400);
        respond(c, stream, "413", "no", 2);
    } else if (sscanf(path, "/trickle/%lld", &n) == 1) {
        field(b, ":status", "200");
        bool going = headers(c, stream, b, false);
        memset(block, 'x', sizeof block);
        for (long long i = 0; going && i < n; i++) {
            going = data(c, stream, block, 50000, false) && data(c, stream, block, 50000, i == n - 1);
            pause_ms(50);
        }
    } else if (strcmp(path, "/deafen") == 0) {
        hold(c);
    } else if (sscanf(path, "/pause-reading/%lld", &n) == 1) {
        say(c, stream, "%zu", received);
    } else if (strcmp(path, "/split-frame") == 0) {
        /* The end of this stream and the first five bytes of a PING, in one record, and the rest of it a moment later. */
        uint8_t wire[64];
        field(b, ":status", "200");
        ended(c, stream);
        sl_h2_write_head(wire, (uint32_t)b->len, H2_HEADERS, H2_END_HEADERS | H2_END_STREAM, stream);
        memcpy(wire + 9, b->bytes, b->len);
        uint8_t ping[17];
        sl_h2_write_head(ping, 8, H2_PING, 0, 0);
        memcpy(ping + 9, "in parts", 8);
        memcpy(wire + 9 + b->len, ping, 5);
        put(c, wire, 9 + b->len + 5);
        pause_ms(150);
        put(c, ping + 5, 12);
    } else if (strcmp(path, "/count/needs-1.1") == 0) {
        frame_u32(c, H2_RST_STREAM, stream, H2_HTTP_1_1_REQUIRED);
    } else if (sscanf(path, "/fuzz/%lld", &n) == 1) {
        fuzz_answer(c, stream, (uint64_t)n);
    } else {
        respond(c, stream, "404", "", 0);
    }
    free(b);
}

/*
 * `/echo-live`: the head at once, and then the body back as it comes, for a client that reads its answer while it's still sending. What's come is only given
 * back as window once it has been sent back, so a client that stops reading stops this sending, which stops this giving it room. After it, `/close/N`,
 * `/rst/N` and `/end/N` close the connection, reset the stream, or end the answer with trailers, once N bytes have been sent back, whether or not the
 * client has finished.
 */
static void echo_live(Conn *c, uint32_t stream, const char *how, Live *live) {
    long long after = -1;
    int then = 0;
    if (sscanf(how, "/close/%lld", &after) == 1) then = 1;
    if (sscanf(how, "/rst/%lld", &after) == 1) then = 2;
    if (sscanf(how, "/end/%lld", &after) == 1) then = 3;
    Block *b = calloc(1, sizeof *b);
    field(b, ":status", "200");
    bool going = headers(c, stream, b, false);
    char *chunk = malloc(1 << 17);
    long long total = 0;
    while (going) {
        pthread_mutex_lock(&c->state);
        Slot *s;
        while ((s = slot_of(c, stream)) && !c->gone && live->len == 0 && !live->ended) {
            struct timespec until;
            clock_gettime(CLOCK_REALTIME, &until);
            until.tv_nsec += 10000000;
            if (until.tv_nsec >= 1000000000) {
                until.tv_sec++;
                until.tv_nsec -= 1000000000;
            }
            pthread_cond_timedwait(&c->changed, &c->state, &until);
        }
        if (!s || c->gone) {
            pthread_mutex_unlock(&c->state);
            break;
        }
        const size_t n = live->len < (1 << 17) ? live->len : (1 << 17);
        memcpy(chunk, live->bytes, n);
        memmove(live->bytes, live->bytes + n, live->len - n);
        live->len -= n;
        const bool ended = live->ended && live->len == 0;
        pthread_mutex_unlock(&c->state);
        if (n > 0) {
            going = data(c, stream, chunk, n, false);
            total += (long long)n;
            if (going) frame_u32(c, H2_WINDOW_UPDATE, 0, (uint32_t)n);
            if (going && !ended) frame_u32(c, H2_WINDOW_UPDATE, stream, (uint32_t)n);
        }
        if (going && then && total >= after) {
            if (then == 1) closing(c);
            if (then == 2) frame_u32(c, H2_RST_STREAM, stream, H2_INTERNAL_ERROR);
            if (then == 3) {
                b->len = 0;
                field(b, "x-sent-back", "early");
                headers(c, stream, b, true);
            }
            break;
        }
        if (going && ended) {
            data(c, stream, "", 0, true);
            break;
        }
    }
    pthread_mutex_lock(&c->state);
    const size_t dropped = live->len;
    live->len = 0;
    live->over = true;
    pthread_mutex_unlock(&c->state);
    if (dropped > 0 && !c->gone) frame_u32(c, H2_WINDOW_UPDATE, 0, (uint32_t)dropped);
    free(chunk);
    free(b);
}

static void *answering(void *arg) {
    Asked *asked = arg;
    if (asked->live) {
        echo_live(asked->c, asked->stream, asked->path + 10, asked->live);
    } else {
        answer(asked->c, asked->stream, asked->method, asked->path, asked->head, asked->head_size, asked->received, asked->hash, &asked->since);
    }
    pthread_mutex_lock(&asked->c->state);
    Slot *s = slot_of(asked->c, asked->stream);
    if (s) {
        s->id = 0;
        if (s->counted) asked->c->open--;
    }
    /* A slot keeps its `live` only while its stream does: one that's been reset and taken by another stream has had it cleared already. */
    if (s && s->live == asked->live) s->live = NULL;
    pthread_mutex_unlock(&asked->c->state);
    if (asked->live) free(asked->live->bytes);
    free(asked->live);
    release(asked->c);
    free(asked);
    return NULL;
}

static void start_answer(Conn *c, Slot *s) {
    if (s->answering || c->mute) return;
    s->answering = true;
    Asked *asked = calloc(1, sizeof *asked);
    asked->c = c;
    asked->live = s->live;
    asked->stream = s->id;
    asked->received = s->received;
    asked->head_size = s->head_size;
    asked->since = s->since;
    SHA256_CTX so_far = s->hash;
    unsigned char digest[SHA256_DIGEST_LENGTH];
    SHA256_Final(digest, &so_far);
    for (int i = 0; i < SHA256_DIGEST_LENGTH; i++) snprintf(asked->hash + i * 2, 3, "%02x", digest[i]);
    snprintf(asked->method, sizeof asked->method, "%s", s->method);
    snprintf(asked->path, sizeof asked->path, "%s", s->path);
    snprintf(asked->head, sizeof asked->head, "%s", s->head);
    atomic_fetch_add(&c->refs, 1);
    pthread_t thread;
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    pthread_attr_setstacksize(&attr, 512 * 1024);
    if (pthread_create(&thread, &attr, answering, asked) != 0) {
        release(c);
        free(asked);
    }
    pthread_attr_destroy(&attr);
}

static void on_field(void *arg, const char *name, size_t name_len, const char *value, size_t value_len) {
    Slot *s = arg;
    if (name_len == 7 && memcmp(name, ":method", 7) == 0) snprintf(s->method, sizeof s->method, "%.*s", (int)value_len, value);
    if (name_len == 5 && memcmp(name, ":path", 5) == 0) {
        snprintf(s->path, sizeof s->path, "%.*s", (int)value_len, value);
        s->path[strcspn(s->path, "?")] = 0;
    }
    s->head_size += name_len + value_len;
    const size_t at = strlen(s->head);
    snprintf(s->head + at, sizeof s->head - at, "%.*s: %.*s\n", (int)name_len, name, (int)value_len, value);
}

/* Some of what's arrived, waiting a moment if there's nothing, so that whoever's writing gets a turn at the session. 0 for nothing yet, and -1 once it's over. */
static int take(Conn *c, uint8_t *into, size_t room) {
    pthread_mutex_lock(&c->ssl_lock);
    const int got = SSL_read(c->ssl, into, (int)room);
    const int why = got > 0 ? 0 : SSL_get_error(c->ssl, got);
    pthread_mutex_unlock(&c->ssl_lock);
    if (got > 0) return got;
    if (why != SSL_ERROR_WANT_READ && why != SSL_ERROR_WANT_WRITE) return -1;
    struct pollfd wait = {c->fd, POLLIN, 0};
    poll(&wait, 1, 10);
    return 0;
}

static void *serve(void *arg) {
    Conn *c = arg;
    uint8_t *buf = malloc(1 << 18);
    size_t len = 0;
    /* The first to arrive gets no handshake at all, for as long as it stays, and the rest are served. */
    if (c->mode == MODE_STALL_FIRST && !atomic_exchange(&stalled_one, true)) {
        while (read(c->fd, buf, 1 << 18) > 0) {}
        free(buf);
        release(c);
        return NULL;
    }
    /* One of those `/few-refuse/N` asked for: closed with no handshake, after a while. */
    int refusing = atomic_load(&few_refusals);
    while (c->mode == MODE_FEW && refusing > 0 && !atomic_compare_exchange_weak(&few_refusals, &refusing, refusing - 1)) {}
    if (c->mode == MODE_FEW && refusing > 0) {
        pause_ms(150);
        free(buf);
        release(c);
        return NULL;
    }
    bool usable = SSL_accept(c->ssl) == 1;
    const unsigned char *chosen = NULL;
    unsigned int chosen_len = 0;
    if (usable) SSL_get0_alpn_selected(c->ssl, &chosen, &chosen_len);
    /* `both` has HTTP/1.1 for a client that didn't offer anything else, and it says the same thing to whatever it's asked. */
    while (usable && chosen_len == 8) {
        const int got = SSL_read(c->ssl, buf + len, (int)((1 << 18) - len));
        if (got <= 0) break;
        len += (size_t)got;
        if (len < 4 || memcmp(buf + len - 4, "\r\n\r\n", 4) != 0) continue;
        len = 0;
        static const char ANSWER[] = "HTTP/1.1 200 OK\r\nContent-Length: 8\r\n\r\nover 1.1";
        if (SSL_write(c->ssl, ANSWER, sizeof ANSWER - 1) <= 0) break;
    }
    usable = usable && chosen_len == 2;
    if (usable) happened(EV_SHAKEN);
    fcntl(c->fd, F_SETFL, fcntl(c->fd, F_GETFL) | O_NONBLOCK);
    if (usable && c->mode == MODE_NOSETTINGS) frame(c, 8, H2_PING, 0, 0, "12345678", 8);
    if (usable && c->mode != MODE_SILENT && c->mode != MODE_NOSETTINGS) {
        uint8_t settings[18];
        size_t n = 0;
        if (c->mode == MODE_FEW) {
            n += sl_h2_write_setting(settings + n, H2_SET_MAX_STREAMS, (uint32_t)c->limit);
            n += sl_h2_write_setting(settings + n, H2_SET_TABLE_SIZE, 0);
            n += sl_h2_write_setting(settings + n, H2_SET_WINDOW, 1000);
        }
        if (c->mode == MODE_NONE) n += sl_h2_write_setting(settings + n, H2_SET_MAX_STREAMS, 0);
        if (c->mode == MODE_WIDE) n += sl_h2_write_setting(settings + n, H2_SET_WINDOW, H2_MAX_WINDOW);
        /* As many streams at once as there are slots for, where the mode says nothing else. */
        if (c->mode != MODE_FEW && c->mode != MODE_NONE) n += sl_h2_write_setting(settings + n, H2_SET_MAX_STREAMS, SLOTS);
        frame(c, (uint32_t)n, H2_SETTINGS, 0, 0, settings, n);
        /* Windows that are never the reason a client stops sending, so that what stops it is the socket. */
        if (c->mode == MODE_WIDE) frame_u32(c, H2_WINDOW_UPDATE, 0, H2_MAX_WINDOW - H2_DEFAULT_WINDOW);
    }
    bool prefaced = false;
    H2Block block = {0};
    while (usable && !c->gone) {
        if (len == (1 << 18)) break;
        /* Not reading, which fills the socket from the other side however wide the windows are. It's still looked at, to find out when the client has gone. */
        if (now_ms() < c->deaf_until) {
            char one;
            const ssize_t there = recv(c->fd, &one, 1, MSG_PEEK | MSG_DONTWAIT);
            if (there == 0 || (there < 0 && errno != EAGAIN && errno != EINTR)) break;
            pause_ms(10);
            continue;
        }
        const int got = take(c, buf + len, (1 << 18) - len);
        if (got < 0) break;
        len += (size_t)got;
        size_t at = 0;
        if (!prefaced) {
            if (len < H2_PREFACE_LEN) continue;
            if (memcmp(buf, H2_PREFACE, H2_PREFACE_LEN) != 0) break;
            prefaced = true;
            at = H2_PREFACE_LEN;
        }
        if (c->mode == MODE_SILENT) {
            len = 0;
            prefaced = false;
            continue;
        }
        for (;;) {
            H2Frame f;
            uint32_t code;
            const char *why;
            const int64_t size = sl_h2_next_frame(buf + at, len - at, 1 << 17, &f, &code, &why);
            if (size <= 0) {
                if (size < 0) usable = false;
                break;
            }
            const uint8_t *payload = buf + at + H2_FRAME_HEAD;
            at += (size_t)size;
            if (f.type == H2_SETTINGS && (f.flags & H2_ACK)) {
                pthread_mutex_lock(&c->state);
                const bool changed = c->coming_count > 0;
                if (changed) {
                    c->limit = c->coming[0];
                    memmove(c->coming, c->coming + 1, (size_t)--c->coming_count * sizeof c->coming[0]);
                }
                pthread_mutex_unlock(&c->state);
                if (changed) happened(EV_ACKED);
            } else if (f.type == H2_SETTINGS) {
                H2Settings theirs;
                sl_h2_settings_default(&theirs);
                theirs.window = (uint32_t)c->first_window;
                sl_h2_read_settings(payload, f.length, &theirs, &why);
                pthread_mutex_lock(&c->state);
                for (int i = 0; i < SLOTS; i++) c->slots[i].window += (int64_t)theirs.window - c->first_window;
                c->first_window = theirs.window;
                pthread_cond_broadcast(&c->changed);
                pthread_mutex_unlock(&c->state);
                if (c->mode != MODE_NOACK) frame(c, 0, H2_SETTINGS, H2_ACK, 0, NULL, 0);
            } else if (f.type == H2_PING) {
                if (f.flags & H2_ACK) {
                    pthread_mutex_lock(&c->state);
                    c->pings_acked++;
                    pthread_mutex_unlock(&c->state);
                    happened(EV_HEARD);
                } else {
                    frame(c, 8, H2_PING, H2_ACK, 0, payload, 8);
                }
            } else if (f.type == H2_WINDOW_UPDATE) {
                const int64_t more = ((uint32_t)payload[0] << 24 | (uint32_t)payload[1] << 16 | (uint32_t)payload[2] << 8 | payload[3]) & 0x7fffffff;
                pthread_mutex_lock(&c->state);
                Slot *s = f.stream ? slot_of(c, f.stream) : NULL;
                if (!f.stream) c->window += more;
                if (s) s->window += more;
                pthread_cond_broadcast(&c->changed);
                pthread_mutex_unlock(&c->state);
            } else if (f.type == H2_RST_STREAM) {
                pthread_mutex_lock(&counts);
                count_resets++;
                pthread_mutex_unlock(&counts);
                pthread_mutex_lock(&c->state);
                if (c->reset_count < 16) c->reset_ids[c->reset_count++] = f.stream;
                Slot *s = slot_of(c, f.stream);
                /* Whoever's answering it finds it gone, and stops. */
                if (s) {
                    s->id = 0;
                    if (s->counted) c->open--;
                }
                pthread_cond_broadcast(&c->changed);
                pthread_mutex_unlock(&c->state);
            } else if (f.type == H2_HEADERS || f.type == H2_CONTINUATION) {
                const uint8_t *content = payload;
                size_t content_len = f.length;
                if (f.type == H2_HEADERS && !sl_h2_frame_content(&f, payload, &content, &content_len, &why)) break;
                if (sl_h2_block_add(&block, &f, content, content_len, 1 << 17) != H2_BLOCK_DONE) continue;
                pthread_mutex_lock(&c->state);
                Slot *s = slot_of(c, 0);
                const bool over = c->open >= c->limit;
                if (block.stream > c->last_stream) c->last_stream = block.stream;
                if (s) {
                    memset(s, 0, sizeof *s);
                    SHA256_Init(&s->hash);
                    s->id = block.stream;
                    s->window = c->first_window;
                    s->counted = true;
                    c->open++;
                }
                pthread_mutex_lock(&counts);
                if (!over && c->open > count_peak) count_peak = c->open;
                if (over) count_over++;
                pthread_mutex_unlock(&counts);
                /* Decoded even when it's turned away, as the table it changes is the connection's. */
                Slot scratch = {0};
                const bool broken = sl_hpack_decode(&c->decoder, block.bytes, block.len, on_field, s ? s : &scratch) != NULL;
                const bool ends = block.ends_stream;
                const uint32_t id = block.stream;
                sl_h2_block_reset(&block);
                if (broken) {
                    pthread_mutex_unlock(&c->state);
                    usable = false;
                    break;
                }
                /* Past the limit, or with every slot held by a stream that hasn't ended: turned away as never looked at, which a client can send again,
                 * and the rest of the connection goes on, as a server with no room for one more stream does. */
                if (over || !s) {
                    if (s) {
                        s->id = 0;
                        c->open--;
                    }
                    pthread_mutex_unlock(&c->state);
                    frame_u32(c, H2_RST_STREAM, id, H2_REFUSED_STREAM);
                    continue;
                }
                pthread_mutex_lock(&events_lock);
                s->since = (Since){events[EV_GATE], ++events[EV_ASKED], events[EV_ACKED]};
                pthread_cond_broadcast(&events_changed);
                pthread_mutex_unlock(&events_lock);
                if (strncmp(s->path, "/echo-live", 10) == 0) s->live = calloc(1, sizeof *s->live);
                s->no_updates = strcmp(s->path, "/no-read") == 0 || c->mode == MODE_WIDE || s->live;
                int pause = 0;
                if (strcmp(s->path, "/deafen") == 0 || (strcmp(s->path, "/early-answer-deaf") == 0 && ++c->asked_deaf == 2)) c->deaf_until = INT64_MAX;
                if (sscanf(s->path, "/pause-reading/%d", &pause) == 1) c->deaf_until = now_ms() + pause;
                /* Something to say before a body's all in, or with no interest in one. */
                s->ended = ends;
                if (ends && s->live) s->live->ended = true;
                if (ends || s->live || strncmp(s->path, "/early-answer", 13) == 0 || strcmp(s->path, "/no-read") == 0 || strcmp(s->path, "/deafen") == 0 ||
                    strncmp(s->path, "/raise-at-gate/", 15) == 0) {
                    start_answer(c, s);
                }
                pthread_mutex_unlock(&c->state);
                /* What's already been read off the socket is still dealt with, which is as it would be. */
            } else if (f.type == H2_DATA) {
                pthread_mutex_lock(&c->state);
                Slot *s = slot_of(c, f.stream);
                bool updates = true, for_stream = true;
                uint32_t away = 0;
                if (s && s->live && s->live->over) {
                    /* For an `/echo-live` whose answer is over: thrown away, and only the connection's window is given back. */
                    for_stream = false;
                } else if (s) {
                    s->received += f.length;
                    /* The first since `/counts` is told, in the middle of its body, that the server never looked at it, and the next is answered. */
                    if (strcmp(s->path, "/count/goaway-mid-once") == 0 && s->received >= 100000 && !s->went_away) {
                        s->went_away = true;
                        pthread_mutex_lock(&counts);
                        if (count_once++ == 0) away = s->id;
                        pthread_mutex_unlock(&counts);
                    }
                    SHA256_Update(&s->hash, payload, f.length); /* nothing here pads its frames */
                    if (f.flags & H2_END_STREAM) s->ended = true;
                    updates = !s->no_updates;
                    if (s->live) {
                        Live *live = s->live;
                        if (live->len + f.length > live->cap) {
                            live->cap = (live->len + f.length) * 2;
                            live->bytes = realloc(live->bytes, live->cap);
                        }
                        memcpy(live->bytes + live->len, payload, f.length);
                        live->len += f.length;
                        if (f.flags & H2_END_STREAM) live->ended = true;
                        pthread_cond_broadcast(&c->changed);
                    }
                    if ((f.flags & H2_END_STREAM) || (strncmp(s->path, "/rst-mid/", 9) == 0 && s->received >= 100000)) start_answer(c, s);
                }
                pthread_mutex_unlock(&c->state);
                if (away) goaway(c, away >= 3 ? away - 2 : 0, H2_NO_ERROR);
                /* Given back at once, a frame at a time, unless the point is that it isn't. */
                if (updates && f.length > 0) {
                    frame_u32(c, H2_WINDOW_UPDATE, 0, f.length);
                    if (for_stream && !(f.flags & H2_END_STREAM)) frame_u32(c, H2_WINDOW_UPDATE, f.stream, f.length);
                }
            }
        }
        memmove(buf, buf + at, len - at);
        len -= at;
    }
    c->gone = true;
    pthread_mutex_lock(&c->state);
    pthread_cond_broadcast(&c->changed);
    pthread_mutex_unlock(&c->state);
    sl_h2_block_free(&block);
    free(buf);
    release(c);
    return NULL;
}

static int choose_h2(SSL *ssl, const unsigned char **out, unsigned char *out_len, const unsigned char *in, unsigned int in_len, void *arg) {
    (void)arg;
    const Conn *c = SSL_get_app_data(ssl);
    for (unsigned int at = 0; at + 1 <= in_len; at += 1 + in[at]) {
        if (in[at] == 2 && at + 3 <= in_len && memcmp(in + at + 1, "h2", 2) == 0) {
            *out = in + at + 1;
            *out_len = 2;
            return SSL_TLSEXT_ERR_OK;
        }
    }
    for (unsigned int at = 0; c->mode == MODE_BOTH && at + 1 <= in_len; at += 1 + in[at]) {
        if (in[at] == 8 && at + 9 <= in_len && memcmp(in + at + 1, "http/1.1", 8) == 0) {
            *out = in + at + 1;
            *out_len = 8;
            return SSL_TLSEXT_ERR_OK;
        }
    }
    return SSL_TLSEXT_ERR_ALERT_FATAL;
}

/* The `control` port, which is plain HTTP/1.1 and counted nowhere, so that asking it changes nothing a test counts: `/seen/NAME/N` and `/open`, as above.
 * Each connection is one request. */
static void *control(void *arg) {
    const int fd = (int)(intptr_t)arg;
    char asked[1024], name[32], text[64];
    size_t len = 0;
    asked[0] = 0;
    while (len < sizeof asked - 1 && !strstr(asked, "\r\n\r\n")) {
        const ssize_t got = read(fd, asked + len, sizeof asked - 1 - len);
        if (got <= 0) break;
        len += (size_t)got;
        asked[len] = 0;
    }
    long long n = 0;
    int64_t now = 0;
    const char *status = "200 OK";
    int size = 0;
    if (sscanf(asked, "GET /seen/%31[a-z]/%lld ", name, &n) == 2) {
        int event = 0;
        while (event < EVENTS && strcmp(EVENT_NAMES[event], name) != 0) event++;
        if (event < EVENTS) {
            const bool came = await_event(event, n, &now);
            size = snprintf(text, sizeof text, came ? "%lld" : "never %lld", (long long)now);
        } else {
            status = "404 Not Found";
        }
    } else if (strncmp(asked, "GET /open ", 10) == 0) {
        size = snprintf(text, sizeof text, "%lld", (long long)happened(EV_GATE));
    } else {
        status = "404 Not Found";
    }
    char whole[256];
    const int all = snprintf(whole, sizeof whole, "HTTP/1.1 %s\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%.*s", status, size, size, text);
    for (int at = 0; at < all;) {
        const ssize_t sent = write(fd, whole + at, (size_t)(all - at));
        if (sent <= 0) break;
        at += (int)sent;
    }
    close(fd);
    return NULL;
}

static int listening(void) {
    const int fd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    const int on = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, sizeof on);
    if (fd < 0 || bind(fd, (struct sockaddr *)&address, sizeof address) != 0 || listen(fd, 128) != 0) {
        perror("can't listen");
        exit(1);
    }
    return fd;
}

static int port_of(int fd) {
    struct sockaddr_in address;
    socklen_t size = sizeof address;
    getsockname(fd, (struct sockaddr *)&address, &size);
    return ntohs(address.sin_port);
}

int main(int argc, char **argv) {
    if (argc != 3) {
        fprintf(stderr, "hostile2 cert key\n");
        return 1;
    }
    signal(SIGPIPE, SIG_IGN);
    tls = SSL_CTX_new(TLS_server_method());
    if (SSL_CTX_use_certificate_chain_file(tls, argv[1]) != 1 || SSL_CTX_use_PrivateKey_file(tls, argv[2], SSL_FILETYPE_PEM) != 1) {
        ERR_print_errors_fp(stderr);
        return 1;
    }
    SSL_CTX_set_alpn_select_cb(tls, choose_h2, NULL);
    /* The control port first, as `both` is the last thing said once everything's listening. */
    struct pollfd listeners[MODES + 1];
    listeners[MODES] = (struct pollfd){listening(), POLLIN, 0};
    printf("control %d\n", port_of(listeners[MODES].fd));
    for (int mode = 0; mode < MODES; mode++) {
        listeners[mode] = (struct pollfd){listening(), POLLIN, 0};
        printf("%s %d\n", MODE_NAMES[mode], port_of(listeners[mode].fd));
    }
    fflush(stdout);
    int number = 0;
    for (;;) {
        if (poll(listeners, MODES + 1, -1) <= 0) continue;
        if (listeners[MODES].revents & POLLIN) {
            const int fd = accept(listeners[MODES].fd, NULL, NULL);
            pthread_t thread;
            pthread_attr_t attr;
            pthread_attr_init(&attr);
            pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
            if (fd >= 0 && pthread_create(&thread, &attr, control, (void *)(intptr_t)fd) != 0) close(fd);
            pthread_attr_destroy(&attr);
        }
        for (int mode = 0; mode < MODES; mode++) {
            if (!(listeners[mode].revents & POLLIN)) continue;
            const int fd = accept(listeners[mode].fd, NULL, NULL);
            if (fd < 0) continue;
            const int on = 1;
            setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, sizeof on);
            Conn *c = calloc(1, sizeof *c);
            c->fd = fd;
            c->mode = mode;
            c->number = ++number;
            c->refs = 1;
            c->window = c->first_window = H2_DEFAULT_WINDOW;
            c->limit = mode == MODE_FEW ? atomic_load(&few_limit) : mode == MODE_NONE ? 0 : 1 << 30;
            c->coming_count = 0;
            pthread_mutex_init(&c->ssl_lock, NULL);
            pthread_mutex_init(&c->write_turn, NULL);
            pthread_mutex_init(&c->state, NULL);
            pthread_cond_init(&c->changed, NULL);
            sl_hpack_decoder_init(&c->decoder, 4096);
            c->ssl = SSL_new(tls);
            SSL_set_fd(c->ssl, fd);
            SSL_set_app_data(c->ssl, c);
            pthread_mutex_lock(&counts);
            count_conns++;
            if (mode == MODE_FEW && few_count < 4096) few_conns[few_count++] = c;
            pthread_mutex_unlock(&counts);
            pthread_t thread;
            pthread_attr_t attr;
            pthread_attr_init(&attr);
            pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
            if (pthread_create(&thread, &attr, serve, c) != 0) release(c);
            pthread_attr_destroy(&attr);
        }
    }
}
