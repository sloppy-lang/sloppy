/*
 * HTTP/2 for `import std/http`'s server, RFC 9113: what a program builds and links only if it serves HTTP/2, by reaching `sl_http_h2_start`. h2.c and hpack.c do the
 * frames and the header blocks, as they do for fetch_h2.c, the client's end.
 *
 * A connection's own task reads and hands out frames, and each stream whose head is in is given to a task of its own, which http.slop spawns, as it would answer
 * a request on a connection of its own. That task reads the body as it arrives, answers, and writes its response a frame at a time. Writes go into one buffer,
 * and a stream's task sees what it added out to the socket: one waits for the socket at a time, and the rest wait for that one. The connection's task never
 * waits to write, only tries, so it's always reading: WINDOW_UPDATEs keep coming while responses go out. Everything's on one thread, so nothing's locked, and
 * what mustn't be cut in two is whatever has no park in it, such as a header block's frames, which go out together.
 *
 * A stream's request is kept as http.c keeps one from HTTP/1.1, in an `HttpConn` of its own that only holds it, so whatever looks at the request a task is
 * answering, as an event stream or a client's address does, finds it there and asks this file for anything that has to be sent.
 */
#include <errno.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <unistd.h>

#define SLOPPY_HTTP_INTERNAL
#include "h2.h"
#include "hpack.h"
#include "http.h"
#include "tasks.h"

/* How much of a body can wait for its task to take it. The connection's is given back as it arrives, so one slow reader holds up only its own stream. */
#define STREAM_WINDOW (256 * 1024)
#define CONN_WINDOW (1024 * 1024)
#define TABLE_SIZE 4096
#define READ_BUFFER 32768
/* How much can be waiting for the socket before a stream that's sending waits for it to go. */
#define OUT_HIGH (64 * 1024)
/* How much of what's said back to a client, such as acknowledgements, can wait for it to read any of it. */
#define REPLY_LIMIT (64 * 1024)
/* How many frames in a row can do nothing for anyone: empty, repeated, for streams that have ended, PINGs and SETTINGS. */
#define NUISANCE_LIMIT 1000
/* How many streams reset under a client that was still sending are remembered, so what it had already sent isn't taken for a flood. */
#define LATE_STREAMS 16
#define BURST_BYTES (256 * 1024)
/* The smallest DATA frame that's sent while there's more to come. */
#define DATA_LEAST 4096
/* When the socket's full and nobody's waiting for it, how often the connection's task tries again. */
#define WRITER_LOOKS_MS 20
/* With streams going, how often the connection's task looks for a stop of the server, which nothing else tells it of. */
#define STOP_LOOKS_MS 200
/* How long the first GOAWAY of a stop waits for its PING to come back before the second says which streams will be answered. */
#define GOAWAY_PING_MS 1000
#define LINGER_MS 500
#define FILE_PIECE 65536
static const uint8_t GOAWAY_PING[8] = {'s', 'l', 'g', 'o', 'a', 'w', 'a', 'y'};

typedef struct H2Conn H2Conn;

/* A stream this end reset while its client could still send, as a gRPC call ended under a client that's writing is, and how much of its window
 * the client still had: that much can arrive after the reset, sent before the client heard of it. */
typedef struct Late {
    uint32_t id;
    int64_t left;
} Late;

/* A task parked on a stream: the one reading its body or sending, and the one waiting for an event stream's client to go. */
typedef struct Waiter {
    SlChan *chan;
    bool parked, changed;
} Waiter;

typedef struct H2Stream {
    uint32_t id;
    H2Conn *h;
    struct H2Stream *next, *next_ready, *next_flush;
    bool listed; /* on the connection's list, which it's on until both sides have ended it */
    bool queued; /* waiting to be handed to a task */
    bool handed, task_done;
    bool streaming; /* an event stream or the like, which a stop of the server ends */
    bool ended; /* the client's END_STREAM */
    bool reset; /* by either side, or the connection's over */
    bool headed, sent_end, hung_up;
    bool large; /* its body is left for its route to read */
    bool has_length;
    bool answered; /* all of a response went */
    bool wants_conn; /* its task waits for the connection's window */
    int refusal; /* a status to refuse the request with, found as its head was read */
    int64_t length, received, taken;
    int64_t held; /* of its body, read whole for its handler, which counts against the connection's `max_held` until its task is done */
    int64_t send_window, recv_window, unacked;
    char *queue; /* what's arrived of its body and hasn't been taken */
    size_t queue_len, queue_cap;
    /* Its task waiting to send, the one waiting for its body, which can be another task of the same handler's, and the one waiting for its client to go. */
    Waiter wake, in, hang;
    int64_t gone; /* the request's `gone`, held, or 0 */
    uint64_t deadline; /* for all of its request to arrive */
    HttpConn conn;
} H2Stream;

struct H2Conn {
    HttpConn *c;
    H2Stream *streams, *ready, *ready_tail;
    H2Stream *flush_waiters; /* whose tasks wait for whoever's writing to the socket */
    int live; /* on the list */
    int running; /* handed out, with a task that hasn't finished */
    int64_t held, max_held; /* bodies read whole for their handlers, all of its streams' together, and how much that can be */
    int64_t reserved; /* what gRPC counts ahead of what's arrived of bodies read as they come, all of its streams' together, which can be `max_held` too */
    uint32_t max_streams, last_id, goaway_id;
    H2Settings peer;
    bool peer_seen, acked, preface;
    bool dead, goaway_sent, goaway_final, peer_goaway, flushing, any_stream;
    bool eof, dying; /* nothing more can be read; on its way to being over */
    bool unparsed; /* `in` has more since frames were last taken from it */
    Waiter self; /* the connection's task, once there's nothing to read */
    uint64_t ack_by, idle_by, block_by, ping_by, stop_look;
    int64_t send_window, recv_window, unacked;
    HpackDecoder decoder;
    HpackEncoder encoder;
    H2Block block;
    char *in;
    size_t in_pos, in_len, in_cap;
    bool must_wait;
    bool read_wants_write; /* OpenSSL can't read on until it's sent something of its own, which it has had to wait for since `write_by` less readTimeout */
    uint64_t write_by;
    char *out;
    size_t out_pos, out_len, out_cap, tls_retry, reply_pending;
    HttpTlsIo write_wants; /* what OpenSSL waits for, with `tls_retry` set */
    uint64_t out_added, out_sent, reply_mark;
    uint32_t nuisance, refusals, resets;
    uint64_t nuisance_at;
    size_t burst;
    Late late[LATE_STREAMS];
    uint32_t late_next;
};

static void wake_drop(SlObj *o) {
    char token;
    while (sl_chan_pop((SlChan *)o, &token)) {}
}

/* Until woken, the deadline, or being cancelled: false for either of the last two. Being woken says nothing about why, so whoever parks looks again. */
static bool park(Waiter *w, uint64_t deadline) {
    if (sl_unwinding) return false;
    if (w->changed) {
        w->changed = false;
        return true;
    }
    const uint64_t now = sl_now_ns();
    if (deadline && now >= deadline) return false;
    if (!w->chan) w->chan = sl_chan_new(1, 1, wake_drop);
    char token;
    w->parked = true;
    (void)sl_chan_recv_within(w->chan, &token, deadline ? (int64_t)(deadline - now) : INT64_MAX);
    w->parked = false;
    w->changed = false;
    if (sl_unwinding) return false;
    return !deadline || sl_now_ns() < deadline;
}

static void wake(Waiter *w) {
    w->changed = true;
    if (!w->parked) return;
    const char token = 1;
    /* Also from a task that's being cancelled, as a stream's task unwinding out of its handler resets its stream, which another task may be waiting on, and a
     * channel refuses even a send that doesn't wait from a task that's being cancelled. */
    SlDefer held = sl_defer_begin();
    (void)sl_chan_try_send(w->chan, &token);
    sl_defer_end(held);
}

/* The connection's task, if it's waiting to read, looks at everything again. */
static void poke(H2Conn *h) {
    const int fd = h->c->fd;
    sl_fd_wake(sl_fd_thread(), fd, false, sl_fd_epoch(fd));
    wake(&h->self);
}

static void notify(H2Stream *s) {
    wake(&s->wake);
    wake(&s->in);
    wake(&s->hang);
}

static char *out_room(H2Conn *h, size_t want) {
    if (h->out_pos > 0 && h->out_pos == h->out_len && !h->tls_retry) h->out_pos = h->out_len = 0;
    if (h->out_len + want > h->out_cap) {
        if (h->out_pos > 0 && !h->tls_retry) {
            memmove(h->out, h->out + h->out_pos, h->out_len - h->out_pos);
            h->out_len -= h->out_pos;
            h->out_pos = 0;
        }
        if (h->out_len + want > h->out_cap) {
            size_t cap = h->out_cap ? h->out_cap : 16384;
            while (cap < h->out_len + want) cap *= 2;
            char *grown = realloc(h->out, cap);
            if (!grown) abort();
            h->out = grown;
            h->out_cap = cap;
        }
    }
    return h->out + h->out_len;
}

static void queue_frame(H2Conn *h, uint8_t type, uint8_t flags, uint32_t stream, const void *payload, size_t len) {
    char *at = out_room(h, H2_FRAME_HEAD + len);
    sl_h2_write_head((uint8_t *)at, (uint32_t)len, type, flags, stream);
    if (len) memcpy(at + H2_FRAME_HEAD, payload, len);
    h->out_len += H2_FRAME_HEAD + len;
    h->out_added += H2_FRAME_HEAD + len;
}

static void queue_u32(H2Conn *h, uint8_t type, uint32_t stream, uint32_t value) {
    const uint8_t payload[4] = {(uint8_t)(value >> 24), (uint8_t)(value >> 16), (uint8_t)(value >> 8), (uint8_t)value};
    queue_frame(h, type, 0, stream, payload, 4);
}

static void queue_goaway(H2Conn *h, uint32_t last, uint32_t code, const char *why) {
    uint8_t payload[8 + 128] = {(uint8_t)(last >> 24), (uint8_t)(last >> 16), (uint8_t)(last >> 8), (uint8_t)last,
                                (uint8_t)(code >> 24), (uint8_t)(code >> 16), (uint8_t)(code >> 8), (uint8_t)code};
    /* Its debug data says why, in words that quote nothing the client sent. */
    size_t n = why ? strlen(why) : 0;
    if (n > 128) n = 128;
    if (n) memcpy(payload + 8, why, n);
    queue_frame(h, H2_GOAWAY, 0, 0, payload, 8 + n);
}

static void die(H2Conn *h, uint32_t code, const char *why);

/* As much as the socket takes now. True if that was all of it. */
static bool write_out(H2Conn *h) {
    HttpConn *c = h->c;
    while (h->out_pos < h->out_len && !h->dead) {
        size_t piece = h->tls_retry ? h->tls_retry : h->out_len - h->out_pos;
        if (!h->tls_retry && piece > BURST_BYTES) piece = BURST_BYTES;
        if (c->tls) {
            const HttpTlsIo wrote = sl_http_tls_ops->write(c->tls, h->out + h->out_pos, piece);
            if (wrote == HTTP_TLS_WANT_READ || wrote == HTTP_TLS_WANT_WRITE) {
                h->tls_retry = piece;
                h->write_wants = wrote;
                return false;
            }
            if (wrote != HTTP_TLS_OK) {
                die(h, H2_NO_ERROR, NULL);
                return false;
            }
        } else {
            const ssize_t wrote = sl_io_write(c->fd, h->out + h->out_pos, piece);
            if (wrote < 0 && errno == EINTR) continue;
            if (wrote < 0 && errno == EAGAIN) return false;
            if (wrote <= 0) {
                die(h, H2_NO_ERROR, NULL);
                return false;
            }
            piece = (size_t)wrote;
        }
        h->out_pos += piece;
        h->out_sent += piece;
        h->tls_retry = 0;
        if (h->out_sent >= h->reply_mark) h->reply_pending = 0;
    }
    if (h->dead) return false;
    h->out_pos = h->out_len = 0;
    h->reply_pending = 0;
    return true;
}

/* A reply to something the client sent. A client that isn't reading mustn't be able to pile these up. */
static void sent_reply(H2Conn *h, size_t size) {
    h->reply_mark = h->out_added;
    h->reply_pending += size;
    if (h->reply_pending > REPLY_LIMIT) die(h, H2_ENHANCE_YOUR_CALM, "it sent more than could be answered while reading none of the answers");
}

/* Everyone waiting to write: for a window, which only a stream still on the list can be, or for the socket, which one that's ended can be too. */
static void wake_writers(H2Conn *h) {
    for (H2Stream *s = h->streams; s; s = s->next) wake(&s->wake);
    for (H2Stream *s = h->flush_waiters; s; s = s->next_flush) wake(&s->wake);
}

/*
 * Until everything added up to `mark` has gone to the socket. One stream's task waits for the socket and the others for that one. A client that takes nothing for
 * `readTimeout` is given up on, connection and all, as nothing else on it can go either. False if it didn't all go.
 */
static bool flush(H2Conn *h, H2Stream *s, uint64_t mark) {
    const int64_t wait_ms = h->c->read_timeout_ms;
    uint64_t deadline = sl_deadline_ms(wait_ms), seen = h->out_sent;
    for (;;) {
        if (h->dead) return false;
        if (h->out_sent >= mark) return true;
        if (h->out_sent != seen) {
            seen = h->out_sent;
            deadline = sl_deadline_ms(wait_ms);
        }
        if (h->flushing && !s) {
            /* The connection's own task, at its end, with a stream's task still seeing the last of its response out. */
            sl_sleep_ms(1);
            if (sl_unwinding || sl_now_ns() >= deadline) return false;
            continue;
        }
        if (h->flushing) {
            s->next_flush = h->flush_waiters;
            h->flush_waiters = s;
            const bool woken = park(&s->wake, deadline);
            for (H2Stream **at = &h->flush_waiters; *at; at = &(*at)->next_flush) {
                if (*at != s) continue;
                *at = s->next_flush;
                break;
            }
            if (!woken && (sl_unwinding || sl_now_ns() >= deadline)) {
                if (!sl_unwinding && h->out_sent == seen) die(h, H2_NO_ERROR, NULL);
                return false;
            }
            continue;
        }
        if (write_out(h)) {
            wake_writers(h);
            continue;
        }
        if (h->dead) return false;
        h->flushing = true;
        SlFdWait waited;
        if (h->tls_retry && h->c->tls && h->write_wants == HTTP_TLS_WANT_READ) {
            /* OpenSSL wants to read, which the connection's task does: it's tried again in a moment. */
            sl_sleep_ms(1);
            waited = sl_unwinding ? SL_FD_CANCELLED : sl_now_ns() >= deadline ? SL_FD_TIMEOUT : SL_FD_READY;
        } else {
            waited = sl_fd_wait(h->c->fd, true, deadline);
            /* OpenSSL says nothing of how much of a write has gone until all of it has, so over TLS the socket having room again is what says the client took some. */
            if (waited == SL_FD_READY && h->c->tls) deadline = sl_deadline_ms(wait_ms);
        }
        h->flushing = false;
        wake_writers(h);
        /* The connection's task may be waiting for this one to have written, as OpenSSL can want to write before it reads. */
        wake(&h->self);
        if (waited == SL_FD_CANCELLED) {
            poke(h);
            return false;
        }
        if (waited == SL_FD_TIMEOUT && h->out_sent == seen) {
            die(h, H2_NO_ERROR, NULL);
            return false;
        }
    }
}

static H2Stream *stream_of(H2Conn *h, uint32_t id) {
    for (H2Stream *s = h->streams; s; s = s->next) {
        if (s->id == id) return s;
    }
    return NULL;
}

static void stream_free(H2Stream *s) {
    if (s->gone) sl_release((SlObj *)(intptr_t)s->gone);
    if (s->wake.chan) sl_release(&s->wake.chan->h);
    if (s->in.chan) sl_release(&s->in.chan->h);
    if (s->hang.chan) sl_release(&s->hang.chan->h);
    if (s->conn.stream_head) sl_release(s->conn.stream_head);
    if (s->queue_len) sl_http_held_more(&s->conn, -(int64_t)s->queue_len);
    sl_http_unhold(&s->conn);
    free(s->conn.buf);
    free(s->queue);
    free(s);
}

/* Off the connection's list, once neither side will send anything more on it. It's freed once its task is done with it too, or if it never had one. */
static void unlist(H2Stream *s) {
    if (!s->listed) return;
    H2Conn *h = s->h;
    for (H2Stream **at = &h->streams; *at; at = &(*at)->next) {
        if (*at != s) continue;
        *at = s->next;
        break;
    }
    s->listed = false;
    s->next = NULL;
    h->live--;
    if (h->live == 0) {
        h->c->idle = true;
        h->idle_by = sl_deadline_ms(h->c->idle_timeout_ms);
    }
    if ((!s->handed && !s->queued) || s->task_done) stream_free(s);
}

/* Over, for the stream: nothing more is read for it, its task hears so, and its request's `gone` is cancelled. */
static void close_stream(H2Stream *s) {
    s->reset = true;
    if (s->queue_len) sl_http_held_more(&s->conn, -(int64_t)s->queue_len);
    s->queue_len = 0;
    if (s->gone) sl_cancel_cancel((SlCancel *)(intptr_t)s->gone);
    notify(s);
    unlist(s);
}

static void reset_stream(H2Stream *s, uint32_t code) {
    if (s->reset) return;
    H2Conn *h = s->h;
    if (!h->dead) {
        queue_u32(h, H2_RST_STREAM, s->id, code);
        sent_reply(h, H2_FRAME_HEAD + 4);
        if (!s->ended && s->recv_window > 0) {
            h->late[h->late_next] = (Late){s->id, s->recv_window};
            h->late_next = (h->late_next + 1) % LATE_STREAMS;
        }
    }
    close_stream(s);
}

/* Whether a frame of `cost` for a stream that's gone was on its way before its client heard of the reset, and so is passed over quietly. A frame that
 * ends what the client was sending is the last there is. No `id` is 0, as `on_frame` ends the connection over a frame for a stream that's sent on 0. */
static bool late_frame(H2Conn *h, uint32_t id, int64_t cost, bool last) {
    for (int i = 0; i < LATE_STREAMS; i++) {
        Late *l = &h->late[i];
        if (l->id != id) continue;
        const bool fits = cost <= l->left;
        l->left -= cost;
        if (!fits || last) l->id = 0;
        return fits;
    }
    return false;
}

/* Once both sides have ended it. */
static void maybe_done(H2Stream *s) {
    if (s->ended && s->sent_end && !s->reset) {
        s->reset = true;
        notify(s);
        unlist(s);
    }
}

static void die(H2Conn *h, uint32_t code, const char *why) {
    if (h->dead || h->dying) return;
    h->dying = true;
    if (code != H2_NO_ERROR) queue_goaway(h, h->last_id, code, why);
    /* Whatever's waiting goes if it can, without waiting: what's wrong may be that it can't. */
    if (!h->flushing && h->out_len > h->out_pos) (void)write_out(h);
    h->dead = true;
    /* What was never handed out is nobody's to answer, and what was hears it's over. */
    while (h->streams) close_stream(h->streams);
    sl_io_shutdown(h->c->fd, SHUT_RDWR);
    poke(h);
}

/* A frame that did nothing for anyone. A few of those are a client keeping its connection alive, and a thousand in a second with nothing useful between them are a flood. */
static void nuisance(H2Conn *h) {
    const uint64_t now = sl_now_ns();
    if (now - h->nuisance_at > 1000000000ull) {
        h->nuisance = 0;
        h->nuisance_at = now;
    }
    if (++h->nuisance > NUISANCE_LIMIT) die(h, H2_ENHANCE_YOUR_CALM, "it sent a thousand frames in a second that did nothing");
}

/* The client resetting a stream it hadn't had all of its answer to, or one turned away. Many of these with nothing answered is the rapid reset of CVE-2023-44487:
 * each new stream costs a task, and its reset makes room for the next at once. */
static void costly(H2Conn *h, uint32_t *count) {
    if (++*count > 2 * h->max_streams + 100) die(h, H2_ENHANCE_YOUR_CALM, "it reset or opened streams faster than they could be answered");
}

static void give_back(H2Conn *h, H2Stream *s, int64_t size) {
    s->unacked += size;
    if (s->reset || s->ended || s->unacked < STREAM_WINDOW / 4) return;
    queue_u32(h, H2_WINDOW_UPDATE, s->id, (uint32_t)s->unacked);
    s->recv_window += s->unacked;
    s->unacked = 0;
}

static void on_data(H2Conn *h, const H2Frame *f, const uint8_t *payload) {
    /* The connection's window counts all of a frame, padding too, and is given back as it comes: what holds a slow reader back is its stream's. */
    h->recv_window -= f->length;
    if (h->recv_window < 0) {
        die(h, H2_FLOW_CONTROL_ERROR, "it sent more than the connection's window allowed");
        return;
    }
    h->unacked += f->length;
    if (h->unacked >= CONN_WINDOW / 2) {
        queue_u32(h, H2_WINDOW_UPDATE, 0, (uint32_t)h->unacked);
        h->recv_window += h->unacked;
        h->unacked = 0;
    }
    const uint8_t *content;
    size_t len;
    const char *why;
    if (!sl_h2_frame_content(f, payload, &content, &len, &why)) {
        die(h, H2_PROTOCOL_ERROR, why);
        return;
    }
    H2Stream *s = stream_of(h, f->stream);
    const bool ends = f->flags & H2_END_STREAM;
    if (!s) {
        /* What was on its way to a stream that's been reset or has ended: within what the stream's window let it send, that's a client that hadn't
         * heard yet, and past it, it's doing nothing for anyone. */
        if (!late_frame(h, f->stream, f->length > 0 ? f->length : 1, ends)) nuisance(h);
        return;
    }
    if (s->ended) {
        reset_stream(s, H2_STREAM_CLOSED);
        return;
    }
    s->recv_window -= f->length;
    if (s->recv_window < 0) {
        reset_stream(s, H2_FLOW_CONTROL_ERROR);
        return;
    }
    if (len == 0 && !ends) {
        nuisance(h);
    } else {
        h->nuisance = 0;
    }
    s->received += (int64_t)len;
    if (s->has_length && s->received > s->length) {
        reset_stream(s, H2_PROTOCOL_ERROR);
        return;
    }
    if (len > 0) {
        if (s->queue_len + len > s->queue_cap) {
            size_t cap = s->queue_cap ? s->queue_cap : 16384;
            while (cap < s->queue_len + len) cap *= 2;
            char *grown = realloc(s->queue, cap);
            if (!grown) abort();
            s->queue = grown;
            s->queue_cap = cap;
        }
        memcpy(s->queue + s->queue_len, content, len);
        s->queue_len += len;
        sl_http_held_more(&s->conn, (int64_t)len);
    }
    /* Padding is nobody's to take, so it's given back now, and the rest as it's taken. */
    give_back(h, s, (int64_t)(f->length - len));
    if (ends) {
        if (s->has_length && s->received != s->length) {
            reset_stream(s, H2_PROTOCOL_ERROR);
            return;
        }
        s->ended = true;
        maybe_done(s);
    }
    wake(&s->in);
}

/* A request's header block, as the head of an HTTP/1.1 request that http.c can read, and what the rules for one make of it. */
typedef struct Fields {
    bool trailers, too_big, any_plain;
    const char *wrong;
    size_t limit, size;
    const char *method, *path, *authority;
    size_t method_len, path_len, authority_len;
    bool scheme, has_host;
    int64_t length;
    bool has_length;
    char *lines, *cookies;
    size_t len, cap, cookies_len, cookies_cap;
} Fields;

static void append(char **to, size_t *len, size_t *cap, const char *from, size_t n) {
    if (*len + n > *cap) {
        size_t grown_cap = *cap ? *cap : 512;
        while (grown_cap < *len + n) grown_cap *= 2;
        char *grown = realloc(*to, grown_cap);
        if (!grown) abort();
        *to = grown;
        *cap = grown_cap;
    }
    memcpy(*to + *len, from, n);
    *len += n;
}

static char *kept(const char *from, size_t n) {
    char *copy = malloc(n + 1);
    if (!copy) abort();
    memcpy(copy, from, n);
    copy[n] = 0;
    return copy;
}

static bool named(const char *name, size_t len, const char *want) { return strlen(want) == len && memcmp(name, want, len) == 0; }

static void on_field(void *arg, const char *name, size_t name_len, const char *value, size_t value_len) {
    Fields *fields = arg;
    if (fields->wrong || fields->too_big) return;
    fields->size += name_len + value_len + 32;
    if (fields->size > fields->limit) {
        fields->too_big = true;
        return;
    }
    if ((fields->wrong = sl_h2_check_field(name, name_len, value, value_len))) return;
    if (name[0] == ':') {
        if (fields->trailers) {
            fields->wrong = "its trailers have a pseudo-header in them";
        } else if (fields->any_plain) {
            fields->wrong = "it has a pseudo-header after other headers";
        } else if (named(name, name_len, ":method")) {
            if (fields->method) {
                fields->wrong = "it has two `:method`";
                return;
            }
            fields->method = kept(value, value_len);
            fields->method_len = value_len;
        } else if (named(name, name_len, ":path")) {
            if (fields->path) {
                fields->wrong = "it has two `:path`";
                return;
            }
            fields->path = kept(value, value_len);
            fields->path_len = value_len;
        } else if (named(name, name_len, ":authority")) {
            if (fields->authority) {
                fields->wrong = "it has two `:authority`";
                return;
            }
            fields->authority = kept(value, value_len);
            fields->authority_len = value_len;
        } else if (named(name, name_len, ":scheme")) {
            if (fields->scheme) fields->wrong = "it has two `:scheme`";
            fields->scheme = true;
        } else {
            fields->wrong = "it has a pseudo-header that a request can't have";
        }
        return;
    }
    fields->any_plain = true;
    if (fields->trailers) return;
    if (named(name, name_len, "content-length")) {
        int64_t parsed = 0;
        bool ok = value_len > 0 && value_len <= 18;
        for (size_t i = 0; ok && i < value_len; i++) {
            ok = value[i] >= '0' && value[i] <= '9';
            parsed = parsed * 10 + (value[i] - '0');
        }
        if (!ok || (fields->has_length && parsed != fields->length)) {
            fields->wrong = "its `content-length` isn't one number that makes sense";
            return;
        }
        fields->has_length = true;
        fields->length = parsed;
    }
    /* Cookies can come a field each, and go to HTTP/1.1 as one line, as RFC 9113 8.2.3 says. */
    if (named(name, name_len, "cookie")) {
        if (fields->cookies_len) append(&fields->cookies, &fields->cookies_len, &fields->cookies_cap, "; ", 2);
        append(&fields->cookies, &fields->cookies_len, &fields->cookies_cap, value, value_len);
        return;
    }
    if (named(name, name_len, "host")) {
        /* The handler is told one host, and as RFC 9113 8.3.1 has it, a request that names two can't say which. Two `host` fields are refused as over HTTP/1.1. */
        if (fields->authority && (value_len != fields->authority_len || strncasecmp(value, fields->authority, value_len) != 0)) {
            fields->wrong = "its `host` isn't its `:authority`";
            return;
        }
        fields->has_host = true;
    }
    append(&fields->lines, &fields->len, &fields->cap, name, name_len);
    append(&fields->lines, &fields->len, &fields->cap, ": ", 2);
    append(&fields->lines, &fields->len, &fields->cap, value, value_len);
    append(&fields->lines, &fields->len, &fields->cap, "\r\n", 2);
}

static void fields_free(Fields *f) {
    free((char *)f->method);
    free((char *)f->path);
    free((char *)f->authority);
    free(f->lines);
    free(f->cookies);
}

/* The request as http.c would have read it: a request line, then the headers, then the body, which `take` adds. 0, or the status to refuse it with. */
static int make_request(H2Stream *s, Fields *f) {
    HttpConn *r = &s->conn;
    char *head = NULL;
    size_t len = 0, cap = 0;
    append(&head, &len, &cap, f->method, f->method_len);
    append(&head, &len, &cap, " ", 1);
    append(&head, &len, &cap, f->path, f->path_len);
    append(&head, &len, &cap, " HTTP/1.1\r\n", 11);
    if (!f->has_host && f->authority) {
        append(&head, &len, &cap, "host: ", 6);
        append(&head, &len, &cap, f->authority, f->authority_len);
        append(&head, &len, &cap, "\r\n", 2);
    }
    if (f->len) append(&head, &len, &cap, f->lines, f->len);
    if (f->cookies_len) {
        append(&head, &len, &cap, "cookie: ", 8);
        append(&head, &len, &cap, f->cookies, f->cookies_len);
        append(&head, &len, &cap, "\r\n", 2);
    }
    append(&head, &len, &cap, "\r\n", 2);
    r->buf = head;
    r->cap = cap;
    r->len = len;
    r->head_len = len;
    const int status = sl_http_parse_head(head, len, &r->head);
    if (status) return status;
    r->head.content_length = 0;
    r->head.keep_alive = false;
    r->head.expect_continue = false;
    return 0;
}

static H2Stream *open_stream(H2Conn *h, uint32_t id) {
    H2Stream *s = calloc(1, sizeof *s);
    if (!s) abort();
    s->id = id;
    s->h = h;
    s->send_window = h->peer.window;
    s->recv_window = STREAM_WINDOW;
    s->deadline = sl_deadline_ms(h->c->read_timeout_ms);
    HttpConn *r = &s->conn;
    r->fd = h->c->fd;
    r->id = h->c->id;
    r->tls = h->c->tls;
    r->tls_ready = true;
    r->unsent_seen = -1;
    r->max_head = h->c->max_head;
    r->max_body = h->c->max_body;
    r->read_timeout_ms = h->c->read_timeout_ms;
    r->idle_timeout_ms = h->c->idle_timeout_ms;
    r->h2s = s;
    s->listed = true;
    s->next = h->streams;
    h->streams = s;
    h->live++;
    if (h->ready_tail) {
        h->ready_tail->next_ready = s;
    } else {
        h->ready = s;
    }
    h->ready_tail = s;
    s->queued = true;
    h->c->idle = false;
    h->any_stream = true;
    return s;
}

static void on_block(H2Conn *h) {
    const uint32_t id = h->block.stream;
    const bool ends = h->block.ends_stream;
    H2Stream *s = stream_of(h, id);
    const bool fresh = !s && id > h->last_id;
    Fields fields = {.trailers = s != NULL, .limit = (size_t)h->c->max_head};
    const char *broken = sl_hpack_decode(&h->decoder, h->block.bytes, h->block.len, on_field, &fields);
    sl_h2_block_reset(&h->block);
    if (broken) {
        fields_free(&fields);
        die(h, H2_COMPRESSION_ERROR, broken);
        return;
    }
    if (s) {
        /* Trailers, which are read, checked and dropped, as a chunked body's are. */
        if (!ends || fields.wrong) {
            reset_stream(s, H2_PROTOCOL_ERROR);
        } else if (s->ended) {
            reset_stream(s, H2_STREAM_CLOSED);
        } else if (s->has_length && s->received != s->length) {
            reset_stream(s, H2_PROTOCOL_ERROR);
        } else {
            s->ended = true;
            maybe_done(s);
            wake(&s->in);
        }
        fields_free(&fields);
        return;
    }
    if (!fresh) {
        /* For a stream that's over, which the client may not have heard yet. */
        fields_free(&fields);
        nuisance(h);
        return;
    }
    h->last_id = id;
    h->nuisance = 0;
    /* Past what a GOAWAY said would be answered, or past what it's said it'll take at once: refused, which a client can always try again. The second counts
     * streams still being answered too, as a reset doesn't stop that. */
    if ((h->goaway_final && id > h->goaway_id) || (uint32_t)h->live >= h->max_streams || (uint32_t)h->running >= 2 * h->max_streams) {
        fields_free(&fields);
        queue_u32(h, H2_RST_STREAM, id, H2_REFUSED_STREAM);
        sent_reply(h, H2_FRAME_HEAD + 4);
        costly(h, &h->refusals);
        return;
    }
    if (fields.wrong || (!fields.too_big && (!fields.method || !fields.path || !fields.scheme))) {
        fields_free(&fields);
        queue_u32(h, H2_RST_STREAM, id, H2_PROTOCOL_ERROR);
        sent_reply(h, H2_FRAME_HEAD + 4);
        costly(h, &h->refusals);
        return;
    }
    s = open_stream(h, id);
    s->has_length = fields.has_length;
    s->length = fields.length;
    if (fields.too_big) {
        s->refusal = 431;
    } else if ((fields.method_len == 7 && memcmp(fields.method, "CONNECT", 7) == 0)) {
        s->refusal = 501;
    } else {
        s->refusal = make_request(s, &fields);
    }
    if (ends) {
        s->ended = true;
        if (s->has_length && s->length != 0) s->refusal = 400;
    }
    fields_free(&fields);
}

static void on_headers(H2Conn *h, const H2Frame *f, const uint8_t *payload) {
    const uint8_t *content = payload;
    size_t len = f->length;
    const char *why;
    if (f->type == H2_HEADERS && !sl_h2_frame_content(f, payload, &content, &len, &why)) {
        die(h, H2_PROTOCOL_ERROR, why);
        return;
    }
    if (f->type == H2_HEADERS) h->block_by = sl_deadline_ms(h->c->read_timeout_ms);
    /* The block before it's decompressed has a limit too, twice what it may come to, as a field that isn't compressed at all takes a few bytes more than it counts for. */
    const int64_t max_head = h->c->max_head;
    const size_t limit = max_head > (int64_t)(SIZE_MAX / 4) ? SIZE_MAX / 2 : (size_t)max_head * 2 + 1024;
    const H2BlockStep step = sl_h2_block_add(&h->block, f, content, len, limit);
    if (step == H2_BLOCK_TOO_LONG) {
        die(h, H2_ENHANCE_YOUR_CALM, "it sent a header block too big to take in");
    } else if (step == H2_BLOCK_DONE) {
        h->block_by = 0;
        on_block(h);
    }
}

static void on_settings(H2Conn *h, const H2Frame *f, const uint8_t *payload) {
    if (f->flags & H2_ACK) {
        if (h->acked) {
            nuisance(h);
        } else {
            h->acked = true;
        }
        return;
    }
    const int64_t before = h->peer.window;
    const char *why;
    const uint32_t wrong = sl_h2_read_settings(payload, f->length, &h->peer, &why);
    if (wrong) {
        die(h, wrong, why);
        return;
    }
    const int64_t change = (int64_t)h->peer.window - before;
    for (H2Stream *s = h->streams; s && change; s = s->next) {
        s->send_window += change;
        if (s->send_window > H2_MAX_WINDOW) {
            die(h, H2_FLOW_CONTROL_ERROR, "its SETTINGS took a stream's window past the most there can be");
            return;
        }
        if (change > 0) wake(&s->wake);
    }
    sl_hpack_encoder_limit(&h->encoder, h->peer.table_size);
    queue_frame(h, H2_SETTINGS, H2_ACK, 0, NULL, 0);
    sent_reply(h, H2_FRAME_HEAD);
    if (h->peer_seen) nuisance(h);
    h->peer_seen = true;
}

static void on_reset(H2Conn *h, const H2Frame *f) {
    H2Stream *s = stream_of(h, f->stream);
    if (!s) {
        if (!late_frame(h, f->stream, 1, true)) nuisance(h);
        return;
    }
    if (!s->answered) costly(h, &h->resets);
    close_stream(s);
}

static void on_window(H2Conn *h, const H2Frame *f, const uint8_t *payload) {
    const uint32_t more = ((uint32_t)payload[0] << 24 | (uint32_t)payload[1] << 16 | (uint32_t)payload[2] << 8 | payload[3]) & 0x7fffffff;
    if (f->stream == 0) {
        if (more == 0) {
            die(h, H2_PROTOCOL_ERROR, "it sent a WINDOW_UPDATE of nothing");
            return;
        }
        h->send_window += more;
        if (h->send_window > H2_MAX_WINDOW) {
            die(h, H2_FLOW_CONTROL_ERROR, "it took the connection's window past the most there can be");
            return;
        }
        /* Only the streams waiting for it: one given a window of its own was woken then. */
        for (H2Stream *s = h->streams; s; s = s->next) {
            if (s->wants_conn) wake(&s->wake);
        }
        return;
    }
    H2Stream *s = stream_of(h, f->stream);
    if (!s) {
        if (!late_frame(h, f->stream, 1, false)) nuisance(h);
        return;
    }
    if (more == 0) {
        reset_stream(s, H2_PROTOCOL_ERROR);
        return;
    }
    s->send_window += more;
    if (s->send_window > H2_MAX_WINDOW) {
        reset_stream(s, H2_FLOW_CONTROL_ERROR);
        return;
    }
    wake(&s->wake);
}

static void final_goaway(H2Conn *h) {
    if (h->goaway_final) return;
    h->goaway_sent = h->goaway_final = true;
    h->goaway_id = h->last_id;
    queue_goaway(h, h->last_id, H2_NO_ERROR, NULL);
}

static void on_frame(H2Conn *h, const H2Frame *f, const uint8_t *payload) {
    if (!sl_h2_block_allows(&h->block, f)) {
        die(h, H2_PROTOCOL_ERROR, f->type == H2_CONTINUATION ? "it sent a CONTINUATION with no header block to carry on" : "it sent something else in the middle of a header block");
        return;
    }
    if (!h->peer_seen && (f->type != H2_SETTINGS || (f->flags & H2_ACK))) {
        die(h, H2_PROTOCOL_ERROR, "the first thing it sent after the preface wasn't its SETTINGS");
        return;
    }
    /* A client's streams are odd, and one it hasn't opened can only be opened by HEADERS, or be talked of by PRIORITY. */
    const bool for_stream = f->type == H2_DATA || f->type == H2_HEADERS || f->type == H2_RST_STREAM || f->type == H2_CONTINUATION || (f->type == H2_WINDOW_UPDATE && f->stream != 0);
    if (for_stream && f->stream % 2 == 0) {
        die(h, H2_PROTOCOL_ERROR, "it sent a frame for a stream a client can't open");
        return;
    }
    if (for_stream && f->type != H2_HEADERS && f->stream > h->last_id && f->stream != h->block.stream) {
        die(h, H2_PROTOCOL_ERROR, "it sent a frame for a stream that was never opened");
        return;
    }
    switch (f->type) {
    case H2_DATA: on_data(h, f, payload); break;
    case H2_HEADERS:
    case H2_CONTINUATION: on_headers(h, f, payload); break;
    case H2_RST_STREAM: on_reset(h, f); break;
    case H2_SETTINGS: on_settings(h, f, payload); break;
    case H2_PUSH_PROMISE: die(h, H2_PROTOCOL_ERROR, "a client can't push"); break;
    case H2_PING:
        if (!(f->flags & H2_ACK)) {
            queue_frame(h, H2_PING, H2_ACK, 0, payload, 8);
            sent_reply(h, H2_FRAME_HEAD + 8);
        } else if (memcmp(payload, GOAWAY_PING, 8) == 0 && h->goaway_sent) {
            final_goaway(h);
        }
        if (!h->dead) nuisance(h);
        break;
    case H2_GOAWAY: h->peer_goaway = true; break;
    case H2_WINDOW_UPDATE: on_window(h, f, payload); break;
    default: nuisance(h); break; /* PRIORITY, which RFC 9113 says to ignore, and kinds nobody knows */
    }
}

/* Everything that's arrived, a frame at a time. */
static void take_frames(H2Conn *h) {
    if (!h->preface) {
        const size_t have = h->in_len - h->in_pos;
        const size_t look = have < H2_PREFACE_LEN ? have : H2_PREFACE_LEN;
        if (memcmp(h->in + h->in_pos, H2_PREFACE, look) != 0) {
            die(h, H2_PROTOCOL_ERROR, "it didn't start with HTTP/2's preface");
            return;
        }
        if (have < H2_PREFACE_LEN) return;
        h->in_pos += H2_PREFACE_LEN;
        h->preface = true;
    }
    while (!h->dead) {
        H2Frame f;
        uint32_t code = 0;
        const char *why = NULL;
        const uint8_t *at = (const uint8_t *)h->in + h->in_pos;
        const int64_t size = sl_h2_next_frame(at, h->in_len - h->in_pos, H2_DEFAULT_FRAME, &f, &code, &why);
        if (size == 0) break;
        if (size < 0) {
            die(h, code, why);
            break;
        }
        on_frame(h, &f, at + H2_FRAME_HEAD);
        h->in_pos += (size_t)size;
    }
}

/* With no streams and nothing to read, a connection can wait a long while for its next, so what it reads and writes into goes back until then: only a frame
 * that's partly here, or a write OpenSSL has to be given again, keeps its buffer. */
static void idle_buffers(H2Conn *h) {
    if (h->in && h->in_pos == h->in_len) {
        free(h->in);
        h->in = NULL;
        h->in_pos = h->in_len = h->in_cap = 0;
    }
    if (h->out && h->out_pos == h->out_len && !h->tls_retry) {
        free(h->out);
        h->out = NULL;
        h->out_pos = h->out_len = h->out_cap = 0;
    }
}

/* Reads what's there into `in`: 1 with something, 0 if it would wait, -1 once it's over. */
static int read_in(H2Conn *h) {
    if (!h->in) {
        h->in = malloc(READ_BUFFER);
        if (!h->in) return -1;
        h->in_cap = READ_BUFFER;
    }
    if (h->in_pos > 0) {
        memmove(h->in, h->in + h->in_pos, h->in_len - h->in_pos);
        h->in_len -= h->in_pos;
        h->in_pos = 0;
    }
    /* No frame is longer than H2_DEFAULT_FRAME, as no SETTINGS here allow more, so with what's left of one moved down there's always room for another. */
    const size_t room = h->in_cap - h->in_len;
    if (room == 0) return 1;
    HttpConn *c = h->c;
    if (c->tls) {
        size_t got = 0;
        bool empty = false;
        switch (sl_http_tls_ops->read(c->tls, h->in + h->in_len, room, &got, &empty)) {
        case HTTP_TLS_OK:
            h->read_wants_write = false;
            h->in_len += got;
            h->must_wait = empty;
            h->burst += got;
            return 1;
        case HTTP_TLS_WANT_READ: h->must_wait = true; return 0;
        case HTTP_TLS_WANT_WRITE:
            /* OpenSSL has something of its own to send before it reads on, and the socket's full. */
            if (!h->read_wants_write) h->write_by = sl_deadline_ms(c->read_timeout_ms);
            h->read_wants_write = true;
            return 0;
        default: return -1;
        }
    }
    const ssize_t got = sl_io_read(c->fd, h->in + h->in_len, room);
    if (got > 0) {
        h->in_len += (size_t)got;
        h->must_wait = (size_t)got < room;
        h->burst += (size_t)got;
        return 1;
    }
    if (got == 0) return -1;
    if (errno == EAGAIN || errno == EINTR) {
        h->must_wait = errno == EAGAIN;
        return 0;
    }
    return -1;
}

static uint64_t sooner(uint64_t a, uint64_t b) { return !a ? b : !b ? a : a < b ? a : b; }

/* Says it's done, then lets the client read that before the socket goes: closing with what it sent still unread would reset the connection, which can lose
 * what it hasn't read yet. */
static void linger(H2Conn *h) {
    HttpConn *c = h->c;
    if (c->tls) sl_http_tls_ops->finish(c->tls);
    sl_io_shutdown(c->fd, SHUT_WR);
    sl_http_discard_reads(c->fd, sl_deadline_ms(LINGER_MS));
}

int64_t sl_http_h2_next(int64_t conn) {
    H2Conn *h = (H2Conn *)(intptr_t)conn;
    HttpConn *c = h->c;
    for (;;) {
        if (sl_unwinding) return 0;
        if (h->ready) {
            H2Stream *s = h->ready;
            h->ready = s->next_ready;
            if (!h->ready) h->ready_tail = NULL;
            s->next_ready = NULL;
            s->queued = false;
            if (s->reset) {
                /* Reset before anyone had it, which is the cheap way to go. */
                if (!s->listed) stream_free(s);
                continue;
            }
            s->handed = true;
            h->running++;
            return (int64_t)(intptr_t)s;
        }
        if (h->dead) return 0;
        if (h->unparsed) {
            h->unparsed = false;
            take_frames(h);
            if (h->live > 0) c->idle = false;
            continue;
        }
        const uint64_t now = sl_now_ns();
        /* A stop of the server: a GOAWAY that still takes streams, and a PING, whose answer says the client has seen it, and then another that says which streams
         * are the last. Those go on, and the connection ends with them, and event streams end now, as they would over HTTP/1.1. */
        if (!h->goaway_sent && sl_http_stopping(c->id)) {
            h->goaway_sent = true;
            queue_goaway(h, 0x7fffffff, H2_NO_ERROR, NULL);
            queue_frame(h, H2_PING, 0, 0, GOAWAY_PING, 8);
            h->ping_by = sl_deadline_ms(GOAWAY_PING_MS);
            for (H2Stream *s = h->streams; s; s = s->next) wake(&s->hang);
        }
        if (h->goaway_sent && !h->goaway_final && now >= h->ping_by) final_goaway(h);
        if (now >= h->stop_look) h->stop_look = now + STOP_LOOKS_MS * 1000000ull;
        if (h->live == 0 && h->peer_goaway) final_goaway(h);
        if (h->live == 0 && h->goaway_final) {
            (void)flush(h, NULL, h->out_added);
            if (!h->dead) linger(h);
            h->dead = true;
            return 0;
        }
        if (!h->acked && h->ack_by && now >= h->ack_by) {
            die(h, H2_SETTINGS_TIMEOUT, "it never acknowledged the server's SETTINGS");
            continue;
        }
        if (h->block_by && now >= h->block_by) {
            die(h, H2_ENHANCE_YOUR_CALM, "it took too long to send a header block");
            continue;
        }
        if (h->live == 0 && now >= h->idle_by && !h->block_by) {
            /* Idle, or never said anything worth waiting for. */
            final_goaway(h);
            continue;
        }
        bool stuck = false;
        if (h->out_len > h->out_pos && !h->flushing) stuck = !write_out(h);
        if (h->dead) continue;

        uint64_t until = h->live == 0 ? h->idle_by : h->stop_look;
        if (!h->acked) until = sooner(until, h->ack_by);
        if (h->block_by) until = sooner(until, h->block_by);
        if (h->goaway_sent && !h->goaway_final) until = sooner(until, h->ping_by);
        if (stuck) until = sooner(until, now + WRITER_LOOKS_MS * 1000000ull);
        if (h->eof) {
            /* Nothing more to read, so only streams going and the time move anything. */
            if (!park(&h->self, until) && sl_unwinding) return 0;
            continue;
        }
        if (h->read_wants_write) {
            /* A client that takes nothing for readTimeout is given up on, as a stream's task gives up on one. Only one task can wait for room at a time, and a
             * stream's that is wakes this once it's done. */
            if (now >= h->write_by) {
                die(h, H2_NO_ERROR, NULL);
                continue;
            }
            until = sooner(until, h->write_by);
            if (h->flushing) {
                if (!park(&h->self, until) && sl_unwinding) return 0;
                continue;
            }
            h->flushing = true;
            const SlFdWait waited = sl_fd_wait(c->fd, true, until);
            h->flushing = false;
            wake_writers(h);
            if (waited == SL_FD_CANCELLED) return 0;
            if (waited == SL_FD_TIMEOUT) continue;
            h->write_by = sl_deadline_ms(c->read_timeout_ms);
        } else if (h->must_wait) {
            h->burst = 0;
            if (h->live == 0) idle_buffers(h);
            const SlFdWait waited = sl_fd_wait(c->fd, false, until);
            if (waited == SL_FD_CANCELLED) return 0;
            if (waited == SL_FD_TIMEOUT) continue;
            h->must_wait = false;
        }
        const int got = read_in(h);
        if (got < 0) {
            /* The client's gone, or a stop shut what it reads. On a stop, what's going gets to finish, and the connection ends with it. */
            if (sl_http_stopping(c->id)) {
                h->eof = true;
                h->peer_goaway = true;
                final_goaway(h);
            } else {
                die(h, H2_NO_ERROR, NULL);
            }
            continue;
        }
        if (got == 0) continue;
        h->unparsed = true;
        /* A client with a lot to say doesn't get to keep every other task waiting. */
        if (h->burst >= BURST_BYTES) {
            h->burst = 0;
            sl_yield();
        }
    }
}

static void serve_h2(void);

int64_t sl_http_h2_start(int64_t max_streams, int64_t max_buffered) {
    HttpConn *c = sl_task_answering(sl_current_task());
    if (!c) return 0;
    serve_h2();
    H2Conn *h = calloc(1, sizeof *h);
    char *in = h ? malloc(READ_BUFFER) : NULL;
    if (!in) {
        free(h);
        return 0;
    }
    h->c = c;
    h->in = in;
    h->in_cap = READ_BUFFER;
    /* What sl_http_next read, from the preface on. */
    const size_t have = c->len - c->pos;
    if (have > READ_BUFFER) {
        free(in);
        free(h);
        return 0;
    }
    memcpy(h->in, c->buf + c->pos, have);
    h->in_len = have;
    h->unparsed = true;
    h->must_wait = c->must_wait;
    h->max_streams = max_streams < 1 ? 1 : max_streams > 0x7fffffff ? 0x7fffffff : (uint32_t)max_streams;
    h->max_held = max_buffered;
    sl_h2_settings_default(&h->peer);
    h->send_window = H2_DEFAULT_WINDOW;
    h->recv_window = CONN_WINDOW;
    h->ack_by = sl_deadline_ms(c->read_timeout_ms);
    /* Before its first stream, a connection has shown no reason to hold a place for long, as before HTTP/1.1's first request. */
    h->idle_by = sl_deadline_ms(c->read_timeout_ms);
    h->stop_look = sl_now_ns();
    c->idle = true;
    sl_hpack_decoder_init(&h->decoder, TABLE_SIZE);
    sl_hpack_encoder_init(&h->encoder, TABLE_SIZE);
    uint8_t settings[24];
    size_t n = sl_h2_write_setting(settings, H2_SET_MAX_STREAMS, h->max_streams);
    n += sl_h2_write_setting(settings + n, H2_SET_WINDOW, STREAM_WINDOW);
    n += sl_h2_write_setting(settings + n, H2_SET_HEADER_LIST, (uint32_t)(c->max_head > 0x7fffffff ? 0x7fffffff : c->max_head));
    n += sl_h2_write_setting(settings + n, H2_SET_ENABLE_PUSH, 0);
    queue_frame(h, H2_SETTINGS, 0, 0, settings, n);
    queue_u32(h, H2_WINDOW_UPDATE, 0, CONN_WINDOW - H2_DEFAULT_WINDOW);
    return (int64_t)(intptr_t)h;
}

void sl_http_h2_end(int64_t conn) {
    H2Conn *h = (H2Conn *)(intptr_t)conn;
    h->dead = true;
    while (h->streams) close_stream(h->streams);
    for (H2Stream *s = h->ready, *next; s; s = next) {
        next = s->next_ready;
        s->queued = false;
        if (!s->listed) stream_free(s);
    }
    if (h->self.chan) sl_release(&h->self.chan->h);
    sl_hpack_decoder_free(&h->decoder);
    sl_hpack_encoder_free(&h->encoder);
    sl_h2_block_free(&h->block);
    free(h->in);
    free(h->out);
    h->c->idle = false;
    free(h);
}

void sl_http_h2_allow(HttpConn *c) { c->h2_ok = true; }

bool sl_http_h2_preface(HttpConn *c) {
    static const char HEAD[] = "PRI * HTTP/2.0\r\n\r\n";
    if (!c->h2_ok || c->len - c->pos < sizeof HEAD - 1 || memcmp(c->buf + c->pos, HEAD, sizeof HEAD - 1) != 0) return false;
    /* `sl_http_next` counted it as a refusal, which it wasn't. */
    sl_http_count_refused(505, -1);
    return true;
}

static H2Stream *stream_at(int64_t stream) { return (H2Stream *)(intptr_t)stream; }

/* Its task is done with it. A stream whose response didn't all go is reset, so the client knows, and one whose client is still sending is told to stop. */
static void release(H2Stream *s) {
    H2Conn *h = s->h;
    if (s->task_done) return;
    if (sl_task_answering(sl_current_task()) == &s->conn) sl_task_set_answering(sl_current_task(), NULL);
    /* Before it's marked done, as a stream that's off the list and done is freed. */
    if (!s->reset && !h->dead) {
        if (!s->sent_end) {
            reset_stream(s, H2_INTERNAL_ERROR);
        } else if (!s->ended) {
            reset_stream(s, H2_NO_ERROR);
        }
    }
    if (s->gone) {
        sl_release((SlObj *)(intptr_t)s->gone);
        s->gone = 0;
    }
    h->held -= s->held;
    s->held = 0;
    sl_http_unhold(&s->conn);
    s->task_done = true;
    h->running--;
    if (!s->listed) stream_free(s);
    poke(h);
}

void sl_http_h2_done(int64_t stream) { release(stream_at(stream)); }

void sl_http_h2_refused(int64_t stream) {
    H2Stream *s = stream_at(stream);
    if (!s->reset && !s->h->dead) reset_stream(s, H2_REFUSED_STREAM);
    release(s);
}

/* What's arrived of the body goes from its queue to the request, and the client gets that much window back. */
static void take(H2Stream *s) {
    if (s->queue_len == 0) return;
    HttpConn *r = &s->conn;
    if (r->len + s->queue_len > r->cap) {
        size_t cap = r->cap ? r->cap : 4096;
        while (cap < r->len + s->queue_len) cap *= 2;
        char *grown = realloc(r->buf, cap);
        if (!grown) abort();
        r->buf = grown;
        r->cap = cap;
    }
    memcpy(r->buf + r->len, s->queue, s->queue_len);
    r->len += s->queue_len;
    s->taken += (int64_t)s->queue_len;
    /* Read whole, it's the request's from here on. Read as it comes, it's the reader's, which counts what it holds itself. */
    if (s->large) {
        sl_http_held_more(r, -(int64_t)s->queue_len);
    } else {
        r->held += (int64_t)s->queue_len;
    }
    give_back(s->h, s, (int64_t)s->queue_len);
    s->queue_len = 0;
}

int64_t sl_http_h2_body(int64_t stream, int64_t large) {
    H2Stream *s = stream_at(stream);
    H2Conn *h = s->h;
    HttpConn *r = &s->conn;
    r->task = sl_current_task();
    sl_task_set_answering(r->task, r);
    if (s->reset) return 0;
    if (s->refusal) {
        sl_http_count_refused(s->refusal, 1);
        return s->refusal;
    }
    /* A body over `max_body`, or of no stated length, for a route that reads it for itself, is left for that route to take as it arrives, as over HTTP/1.1. */
    if (large && sl_http_large_taker && !(s->ended && s->received <= r->max_body) && (!s->has_length || s->length > r->max_body)) {
        r->head.content_length = s->has_length ? s->length : 0;
        if (sl_http_large_taker(r, large)) {
            if (!s->has_length) r->large = INT64_MAX;
            s->large = true;
            return 1;
        }
        r->head.content_length = 0;
    }
    if (s->has_length && s->length > r->max_body) {
        sl_http_count_refused(413, 1);
        return 413;
    }
    for (;;) {
        /* All of a connection's streams hold their bodies within `max_held` together, until their tasks are done. One alone can always have `max_body`, so
         * it's what others hold that turns one away. */
        const int64_t more = (int64_t)s->queue_len;
        if (more > 0 && ((h->held > s->held && h->held + more > h->max_held) || sl_http_over_budget(r, r->held + more))) {
            sl_http_count_refused(503, 1);
            return 503;
        }
        take(s);
        s->held += more;
        h->held += more;
        /* The window it gave back, which a client may be waiting for. */
        if (!h->flushing && h->out_len > h->out_pos && !write_out(h)) poke(h);
        if (s->reset) return 0;
        if (s->taken > r->max_body) {
            sl_http_count_refused(413, 1);
            return 413;
        }
        if (s->ended) break;
        if (!park(&s->in, s->deadline)) {
            if (sl_unwinding) return 0;
            if (sl_now_ns() >= s->deadline) {
                sl_http_count_refused(408, 1);
                return 408;
            }
        }
    }
    r->head.content_length = s->taken;
    return 1;
}

SlString *sl_http_h2_method(int64_t stream) { return sl_http_method(&stream_at(stream)->conn); }
SlString *sl_http_h2_path(int64_t stream) { return sl_http_path(&stream_at(stream)->conn); }
SlString *sl_http_h2_query(int64_t stream) { return sl_http_query(&stream_at(stream)->conn); }
SlString *sl_http_h2_head(int64_t stream) { return sl_http_head(&stream_at(stream)->conn); }
SlString *sl_http_h2_bytes(int64_t stream) { return sl_http_body(&stream_at(stream)->conn); }
int64_t sl_http_h2_serial(int64_t stream) { return sl_http_serial(&stream_at(stream)->conn); }

void sl_http_h2_watch(int64_t stream, int64_t gone) {
    H2Stream *s = stream_at(stream);
    if (s->gone) sl_release((SlObj *)(intptr_t)s->gone);
    s->gone = gone;
    if (s->reset || s->h->dead) sl_cancel_cancel((SlCancel *)(intptr_t)gone);
}

/* Whether a header line's name is one that's only about an HTTP/1.1 connection, which HTTP/2 doesn't let a message have. */
static bool hop_by_hop(const char *name, size_t len) {
    static const char *const NAMES[] = {"connection", "keep-alive", "proxy-connection", "transfer-encoding", "upgrade"};
    for (size_t i = 0; i < sizeof NAMES / sizeof *NAMES; i++) {
        if (strlen(NAMES[i]) == len && strncasecmp(name, NAMES[i], len) == 0) return true;
    }
    return false;
}

static bool secret(const char *name, size_t len) { return (len == 10 && memcmp(name, "set-cookie", 10) == 0) || (len == 13 && memcmp(name, "authorization", 13) == 0); }

/* A header block, from `:status` or for trailers, and `lines` in HTTP/1.1's form, as HEADERS and as many CONTINUATION frames as it takes. All at once, with no park,
 * so blocks reach the client's table in the order they left this one's. */
static void send_block(H2Stream *s, int status, SlString *lines, const char *extra, size_t extra_len, int64_t length, bool ends) {
    H2Conn *h = s->h;
    /* A field takes at most 32 bytes more than its name and value, as `hpack_room` says, and every line has a line break. */
    size_t text = extra_len, fields = 4;
    if (lines) text += (size_t)lines->len;
    for (size_t i = 0; lines && i < (size_t)lines->len; i++) fields += lines->bytes[i] == '\n';
    for (size_t i = 0; i < extra_len; i++) fields += extra[i] == '\n';
    const size_t room = text + fields * 32 + 256;
    uint8_t *block = malloc(room);
    char *lower = malloc(room);
    if (!block || !lower) abort();
    size_t n = 0;
    if (status) {
        char digits[24];
        int len = snprintf(digits, sizeof digits, "%d", status);
        n += sl_hpack_encode(&h->encoder, block + n, ":status", 7, digits, (size_t)len, HPACK_INDEXED);
        SlString *date = sl_http_date_now();
        n += sl_hpack_encode(&h->encoder, block + n, "date", 4, date->bytes, (size_t)date->len, HPACK_PLAIN);
        sl_release(date);
        if (length >= 0) {
            len = snprintf(digits, sizeof digits, "%lld", (long long)length);
            n += sl_hpack_encode(&h->encoder, block + n, "content-length", 14, digits, (size_t)len, HPACK_PLAIN);
        }
    }
    for (int part = 0; part < 2; part++) {
        const char *at = part == 0 ? (lines ? lines->bytes : NULL) : extra, *end = at ? at + (part == 0 ? (lines ? lines->len : 0) : (int64_t)extra_len) : NULL;
        while (at && at < end) {
            const char *line_end = memchr(at, '\n', (size_t)(end - at));
            if (!line_end) line_end = end;
            const char *colon = memchr(at, ':', (size_t)(line_end - at));
            const char *next = line_end < end ? line_end + 1 : end;
            if (!colon) {
                at = next;
                continue;
            }
            const size_t name_len = (size_t)(colon - at);
            for (size_t i = 0; i < name_len; i++) lower[i] = at[i] >= 'A' && at[i] <= 'Z' ? (char)(at[i] + 32) : at[i];
            const char *value = colon + 1;
            size_t value_len = (size_t)(line_end - value);
            while (value_len > 0 && (value[0] == ' ' || value[0] == '\t')) value++, value_len--;
            while (value_len > 0 && (value[value_len - 1] == ' ' || value[value_len - 1] == '\t' || value[value_len - 1] == '\r')) value_len--;
            if (name_len > 0 && !hop_by_hop(lower, name_len) && !(status && name_len == 14 && memcmp(lower, "content-length", 14) == 0)) {
                n += sl_hpack_encode(&h->encoder, block + n, lower, name_len, value, value_len, secret(lower, name_len) ? HPACK_NEVER : HPACK_INDEXED);
            }
            at = next;
        }
    }
    free(lower);
    const size_t frame = h->peer.frame_size < H2_DEFAULT_FRAME ? h->peer.frame_size : H2_DEFAULT_FRAME;
    size_t sent = 0;
    do {
        const size_t piece = n - sent < frame ? n - sent : frame;
        const bool last = sent + piece == n;
        const uint8_t flags = (uint8_t)((last ? H2_END_HEADERS : 0) | (sent == 0 && ends ? H2_END_STREAM : 0));
        queue_frame(h, sent == 0 ? H2_HEADERS : H2_CONTINUATION, flags, s->id, block + sent, piece);
        sent += piece;
    } while (sent < n);
    free(block);
    if (status) s->headed = true;
    if (ends) {
        s->sent_end = true;
        s->answered = true;
        h->resets = h->refusals = 0;
        maybe_done(s);
    }
}

/*
 * A run of a response's body as DATA frames, and with `ends` the last of it. The run is in memory already, so nothing between looking at the windows and taking
 * from them can park, which keeps every stream within what the client allowed. A client that gives no window for `readTimeout` has the stream reset: a zero
 * window is how a client would hold a stream, and its task, forever. False if not all of it went.
 */
static bool send_data(H2Stream *s, const char *from, size_t len, bool ends) {
    H2Conn *h = s->h;
    size_t sent = 0;
    int bursts = 0;
    if (len == 0 && ends && !s->reset && !h->dead) {
        queue_frame(h, H2_DATA, H2_END_STREAM, s->id, NULL, 0);
        s->sent_end = true;
        s->answered = true;
        h->resets = h->refusals = 0;
        maybe_done(s);
        return true;
    }
    uint64_t stall = 0;
    while (sent < len) {
        if (s->reset || h->dead || sl_unwinding) return false;
        int64_t room = h->send_window < s->send_window ? h->send_window : s->send_window;
        /* No frame smaller than DATA_LEAST but the rest of the run, or half of what the client lets a stream have to start with, as one that gives its window back a
         * byte at a time would otherwise have a frame of a byte sent for each: CVE-2019-9511's data dribble. */
        int64_t least = (int64_t)h->peer.window / 2 < DATA_LEAST ? (int64_t)h->peer.window / 2 : DATA_LEAST;
        if (least > (int64_t)(len - sent)) least = (int64_t)(len - sent);
        if (least < 1) least = 1;
        if (room < least) {
            /* What's been added has to be out before there's any point waiting to be told there's room for more. */
            if (h->out_len > h->out_pos && !flush(h, s, h->out_added)) return false;
            if (!stall) stall = sl_deadline_ms(h->c->read_timeout_ms);
            if ((h->send_window < s->send_window ? h->send_window : s->send_window) >= least) continue;
            s->wants_conn = h->send_window < least;
            const bool woken = park(&s->wake, stall);
            s->wants_conn = false;
            if (!woken && !sl_unwinding && sl_now_ns() >= stall) {
                reset_stream(s, H2_CANCEL);
                return false;
            }
            continue;
        }
        stall = 0;
        const int64_t frame = h->peer.frame_size < H2_DEFAULT_FRAME ? h->peer.frame_size : H2_DEFAULT_FRAME;
        if (room > frame) room = frame;
        if ((size_t)room > len - sent) room = (int64_t)(len - sent);
        h->send_window -= room;
        s->send_window -= room;
        const bool last = ends && sent + (size_t)room == len;
        queue_frame(h, H2_DATA, last ? H2_END_STREAM : 0, s->id, from + sent, (size_t)room);
        sent += (size_t)room;
        if (last) {
            s->sent_end = true;
            s->answered = true;
            h->resets = h->refusals = 0;
            maybe_done(s);
        }
        if (h->out_len - h->out_pos > OUT_HIGH && !flush(h, s, h->out_added)) return false;
        /* A client that keeps up never makes this wait, and others are owed a turn all the same. */
        if (++bursts % 16 == 0) {
            sl_yield();
            if (sl_unwinding) return false;
        }
    }
    return true;
}

static void send_trailers(H2Stream *s, const char *lines, size_t len) {
    if (s->reset || s->h->dead) return;
    send_block(s, 0, NULL, lines, len, -1, true);
}

/* What a file that's gone by the time it's sent gets, as over HTTP/1.1. */
static void respond_gone(H2Stream *s) {
    static SlString TYPE = SL_LITERAL("Content-Type: application/problem+json\r\n");
    SlString *body = sl_http_own_problem(404);
    send_block(s, 404, &TYPE, NULL, 0, body->len, false);
    (void)send_data(s, body->bytes, (size_t)body->len, true);
    sl_release(body);
}

/* A file as DATA frames, read a piece at a time: sendfile can't put frames around what it sends. */
static void respond_with_file(H2Stream *s, int status, SlString *headers, SlString *spec, const char *trailers, size_t trailers_len) {
    int64_t size = 0;
    SlString *head = headers;
    const int file = sl_http_open_file(spec, &head, &size);
    if (file < 0) {
        if (!sl_unwinding) respond_gone(s);
        return;
    }
    const bool body = !s->conn.head.is_head && size > 0;
    send_block(s, status, head, NULL, 0, size, !body && !trailers);
    sl_release(head);
    char *piece = body ? malloc(FILE_PIECE) : NULL;
    for (int64_t at = 0; body && at < size;) {
        const size_t want = size - at < FILE_PIECE ? (size_t)(size - at) : FILE_PIECE;
        if (!piece || sl_fs_pread(file, piece, want, at, sl_blocking_fs) != (int64_t)want || sl_unwinding) break;
        at += (int64_t)want;
        if (!send_data(s, piece, want, at == size && !trailers)) break;
    }
    free(piece);
    close(file);
    if (trailers && s->headed && !s->sent_end && !s->reset) send_trailers(s, trailers, trailers_len);
}

void sl_http_h2_respond(int64_t stream, int64_t status, SlString *headers, SlString *body, SlString *file) {
    H2Stream *s = stream_at(stream);
    H2Conn *h = s->h;
    if (s->headed || s->reset || h->dead) return;
    SlString rest;
    size_t trailers_len = 0;
    const char *trailers = file->len ? sl_http_trailers(file, &trailers_len, &rest) : NULL;
    if (!trailers) rest = (SlString){.len = file->len, .bytes = file->bytes};
    const bool none = status == 204 || status == 304, empty = status == 205; /* a 205 has no body either, and says a length of 0 */
    if (rest.len > 0 && body->len == 0 && !none && !empty) {
        respond_with_file(s, (int)status, headers, &rest, trailers, trailers_len);
    } else {
        const bool any = !none && !empty && !s->conn.head.is_head && body->len > 0;
        if (none || empty || s->conn.head.is_head) trailers = NULL;
        send_block(s, (int)status, headers, NULL, 0, none ? -1 : empty ? 0 : body->len, !any && !trailers);
        if (any) (void)send_data(s, body->bytes, (size_t)body->len, !trailers);
        if (trailers && !s->sent_end && !s->reset) send_trailers(s, trailers, trailers_len);
    }
    /* A little is left for the connection's task, which writes it with whatever else the streams answered meanwhile in one go; past OUT_HIGH this one waits for it to go. */
    if (h->dead) return;
    if (h->out_len - h->out_pos > OUT_HIGH) {
        (void)flush(h, s, h->out_added);
    } else {
        poke(h);
    }
}

/* An event stream, or anything else sent as it's made: the head goes with the first write, and until then the request can still be answered some other way. */
static int64_t stream_open(HttpConn *c, SlString *headers) {
    H2Stream *s = c->h2s;
    if (s->headed || s->reset) return 0;
    sl_retain(headers);
    c->stream_head = headers;
    s->streaming = true;
    return (int64_t)(intptr_t)c;
}

static void stream_write(HttpConn *c, SlString *text) {
    H2Stream *s = c->h2s;
    H2Conn *h = s->h;
    if (sl_unwinding) return;
    SlString *head = c->stream_head;
    c->stream_head = NULL;
    if (head && !s->reset && !h->dead) send_block(s, 200, head, NULL, 0, -1, false);
    if (head) sl_release(head);
    if (!send_data(s, text->bytes, (size_t)text->len, false) || !flush(h, s, h->out_added)) {
        /* What's sending stops wherever it next gives way, which is here. */
        notify(s);
        sl_yield();
    }
}

static void stream_wait(HttpConn *c) {
    H2Stream *s = c->h2s;
    while (!s->reset && !s->h->dead && !s->hung_up && !s->h->goaway_sent) {
        if (!park(&s->hang, 0) && sl_unwinding) return;
    }
}

static void stream_hang_up(HttpConn *c) {
    H2Stream *s = c->h2s;
    s->hung_up = true;
    wake(&s->hang);
}

/* With nothing sent, the request is answered the usual way. Otherwise it ends, or with `finished` false, as an array that broke off, is reset. */
static void stream_end(HttpConn *c, bool finished) {
    H2Stream *s = c->h2s;
    H2Conn *h = s->h;
    if (c->stream_head) {
        sl_release(c->stream_head);
        c->stream_head = NULL;
        return;
    }
    if (s->sent_end || s->reset || h->dead) return;
    if (finished) {
        (void)send_data(s, NULL, 0, true);
    } else {
        reset_stream(s, H2_INTERNAL_ERROR);
    }
    if (!h->dead) (void)flush(h, s, h->out_added);
}

/* The end of a stream whose head has gone, as trailers, as gRPC ends with its status. Not one of `OPS`, so a server that never ends a stream so
 * doesn't have it: what reaches this is linked with this file, as what reaches `sl_http_h2_start` is. */
void sl_http_h2_trail(int64_t stream, SlString *lines) {
    HttpConn *c = (HttpConn *)(intptr_t)stream;
    H2Stream *s = c->h2s;
    if (!s || !c->chunked || c->stream_head) return;
    c->chunked = false;
    H2Conn *h = s->h;
    if (!s->headed || s->sent_end || s->reset || h->dead) return;
    send_trailers(s, lines->bytes, (size_t)lines->len);
    if (!h->dead) (void)flush(h, s, h->out_added);
}

/* For a body left for its route: what's arrived goes after what's in `buf`, and at its end `large` says how much is left, which with no stated length wasn't known. */
static Filled stream_fill(HttpConn *c, uint64_t deadline, int64_t most) {
    H2Stream *s = c->h2s;
    H2Conn *h = s->h;
    for (;;) {
        if (s->queue_len > 0) {
            if (s->taken + (int64_t)s->queue_len > most) return FILL_TOO_LARGE;
            take(s);
            if (!h->flushing && h->out_len > h->out_pos && !write_out(h)) poke(h);
            if (s->ended) c->large = (int64_t)(c->len - c->pos - c->consumed);
            return FILL_DATA;
        }
        if (s->ended) {
            c->large = (int64_t)(c->len - c->pos - c->consumed);
            return FILL_DATA;
        }
        if (s->reset || h->dead) return FILL_GONE;
        if (!park(&s->in, deadline)) return sl_unwinding ? FILL_GONE : FILL_TIMEOUT;
    }
}

static int64_t stream_window(HttpConn *c) {
    const H2Stream *s = c->h2s;
    return s->ended || s->reset || s->recv_window < 0 ? 0 : s->recv_window;
}

static int64_t stream_reserve(HttpConn *c, int64_t want, int64_t had) {
    H2Conn *h = ((H2Stream *)c->h2s)->h;
    const int64_t others = h->reserved - had;
    if (want > had && others > 0 && others + want > h->max_held) want = h->max_held - others > had ? h->max_held - others : had;
    h->reserved = others + want;
    return want;
}

static const HttpH2Ops OPS = {stream_open, stream_write, stream_wait, stream_hang_up, stream_end, stream_fill, stream_window, stream_reserve};

static void h2_can_be_served(void) { sl_http_h2_ops = &OPS; }

/* By each connection as it starts, so whoever has a stream of one sees the table. */
static void serve_h2(void) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, h2_can_be_served);
}
