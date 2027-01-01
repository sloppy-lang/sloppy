/*
 * HTTP/2 for `import std/fetch`: connections shared by many requests, each as a stream. It's linked along with fetch_tls.c, and spoken over TLS to a server that chose it by
 * ALPN. Without TLS it's spoken by prior knowledge, only to a client given `plain: fetch.http2()`, which links this file alone. fetch.c knows it only through
 * `sl_fetch_h2_ops`. h2.c and hpack.c do the frames and the header blocks, and know nothing of this.
 *
 * A connection has no task of its own. Of the tasks waiting on one, one reads, handing what it finds to the right streams and waking their tasks, until its own has what it was
 * waiting for; then it wakes another to take over. Writes go into one buffer, a frame at a time, and whoever added something sees it out. Everything's on one thread, as a
 * connection waits on the reactor of the thread that opened it, so nothing here is locked, and what must not be interrupted is whatever has no park in it.
 * A request whose body goes alongside its answer has two tasks on its stream, one sending and one reading, each waiting at a `FetchWaiter` of its own.
 */
#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <unistd.h>

#include "fetch.h"
#include "h2.h"
#include "hpack.h"

/* How much of a body can be waiting for whoever reads it: what a stream that isn't read holds. */
#define STREAM_WINDOW (256 * 1024)
/* The connection's is given back as data arrives, so all it has to be is enough for a few frames from each of a few streams. */
#define CONN_WINDOW (1024 * 1024)
#define MAX_STREAMS 100
#define TABLE_SIZE 4096
/* How much of what's sent back to a server, such as an acknowledgement, can wait for it to read any of it. */
#define REPLY_LIMIT (64 * 1024)
/* How much of requests' bodies can be waiting for the socket before whoever's sending waits too. */
#define OUT_HIGH (256 * 1024)
/* How many frames in a second, with nothing useful between them, can do nothing for anyone. */
#define NUISANCE_LIMIT 1000
#define BURST_BYTES (256 * 1024)
#define MAX_INTERIM 8
#define READ_BUFFER 32768
/* When nobody's reading and the socket's full, how often whoever's writing looks at what's come in, as a server may be waiting for that before it reads any more. */
#define WRITER_LOOKS_MS 20

typedef struct H2Conn H2Conn;

enum { DONE_NOT, DONE_OK, DONE_FAILED, DONE_AGAIN, DONE_STALE, DONE_HTTP1 };

typedef struct H2Stream {
    uint32_t id;
    FetchCall *call;
    H2Conn *conn;
    struct H2Stream *next;
    int done; /* how it ended, once it's off the connection */
    bool wants_window, sent_end;
    bool heard; /* the server has said something about it, so it has been looked at */
    bool headed, no_body, has_length;
    int interim;
    int64_t expected, received;
    int64_t send_window, recv_window, unacked;
    int64_t owed; /* how much of what's been sent hasn't been given back as window */
    uint64_t opened;
    uint64_t waiting_since; /* when it began to wait for room in a window that it still hasn't had, by the connection's count, or 0 */
    char *queue; /* of a streamed body, until `next` takes it */
    size_t queue_pos, queue_len, queue_cap;
} H2Stream;

struct H2Conn {
    FetchConn *base;
    H2Conn *prev, *next;
    int refs; /* one for the list it's in, and one for each stream a request still holds */
    bool listed, idle, forked;
    H2Stream *streams;
    int live;
    uint32_t next_id;
    H2Settings peer;
    bool peer_seen, acked;
    uint64_t ack_by, heard_at;
    int64_t send_window, recv_window, unacked, owed;
    HpackDecoder decoder;
    HpackEncoder encoder;
    H2Block block;
    char *out;
    size_t out_pos, out_len, out_cap, tls_retry, reply_pending;
    uint64_t out_added, out_sent, reply_mark;
    FetchTlsIo write_wants;
    FetchWaiter *reader, *flusher;
    bool goaway, draining, dead;
    bool reading; /* whoever is `reader` is handling frames now, rather than waiting */
    uint32_t last_id;
    int64_t dead_kind;
    char dead_why[160];
    uint32_t nuisance;
    uint64_t nuisance_at; /* when `nuisance` started counting again, as it does each second */
    /* How much of a body can still come for streams this end has reset, which the windows they had allow: a server that sent a lot of small frames before
     * it heard sends them anyway, and those aren't a nuisance. It's never more than the connection's window, so it can't be saved up. */
    int64_t after_reset;
    size_t burst;
    int64_t max_head;
    uint64_t waits; /* how many times a stream has begun to wait for room, which orders them */
    /* Requests waiting for a stream, in the order they came, and how many have been woken with one kept for them that they haven't taken yet. */
    FetchCall *queue, *queue_last;
    int handed;
};

/* Each thread's connections that have streams on them, and who's connecting where. What has no streams is in fetch.c's idle list. */
typedef struct Dial {
    struct Dial *next;
    char host[256];
    int port;
    int64_t config;
    uint64_t serial;
    /* Who waits for it, in the order they came, and where the next to come goes. They're woken in that order, and a thread runs what it wakes in the order
     * it woke them, so the first to come is the first to look for a stream on what's been made, and those that find none wait for one in that order too. */
    FetchCall *waiters, **waiters_end;
    bool made; /* that it ended with a connection there */
} Dial;

/* What's been learnt about a few places, for a while, found by a hash of where each is, as being wrong about one only costs a wait or a connection. */
typedef struct Known {
    uint64_t place, until;
    int what;
} Known;
#define KNOWN_PLACES 32
#define KNOWN_FOR_MS (10 * 60 * 1000)

static _Thread_local struct {
    H2Conn *first;
    Dial *dials;
    uint64_t dial_serial;
    uint64_t tickets; /* how many requests have begun to wait for a stream, which orders them */
    int waiting; /* how many are waiting for one now, on any connection */
    Known known[KNOWN_PLACES];
    unsigned next_known;
    pid_t pid;
} busy;

static uint64_t place_of(const FetchCall *c, int64_t config) {
    uint64_t hash = 0xcbf29ce484222325ull ^ (uint64_t)config;
    hash = (hash ^ (uint64_t)c->parsed.port) * 0x100000001b3ull;
    for (const char *at = c->parsed.host; *at; at++) hash = (hash ^ (uint8_t)*at) * 0x100000001b3ull;
    return hash ? hash : 1;
}

static int h2_knows(const FetchCall *c, int64_t config) {
    const uint64_t place = place_of(c, config), now = sl_now_ns();
    for (int i = 0; i < KNOWN_PLACES; i++) {
        if (busy.known[i].place == place) return busy.known[i].until > now ? busy.known[i].what : FETCH_PLACE_UNKNOWN;
    }
    return FETCH_PLACE_UNKNOWN;
}

static void h2_learned(const FetchCall *c, int64_t config, int what) {
    const uint64_t place = place_of(c, config);
    Known *slot = NULL;
    for (int i = 0; i < KNOWN_PLACES && !slot; i++) {
        if (busy.known[i].place == place) slot = &busy.known[i];
    }
    if (!slot && what == FETCH_PLACE_UNKNOWN) return;
    if (!slot) slot = &busy.known[busy.next_known++ % KNOWN_PLACES];
    *slot = (Known){place, sl_deadline_ms(KNOWN_FOR_MS), what};
}

/* After a fork, the connections here are the parent's, and so are the tasks that were on them. */
static void after_fork(void) {
    const pid_t now = getpid();
    if (busy.pid == now) return;
    busy.pid = now;
    busy.first = NULL;
    busy.dials = NULL;
    busy.waiting = 0;
}

static void wake_drop(SlObj *o) {
    char token;
    while (sl_chan_pop((SlChan *)o, &token)) {}
}

/*
 * Who reads a connection. Its socket has one reader at a time, `reader`, the one task that may wait on it; everyone else waits on a channel of its own,
 * and whoever reads wakes them. Each place that makes a task the reader has found there's none, with nothing in between that can wait, so there are never
 * two. `catch_up` only takes what's already arrived, and never waits, so it needs no turn.
 *
 * Who may be the reader: a stream's task in `await`, waiting for its own stream; one waiting for a stream in this connection's line, in `wait_for_stream`;
 * one waiting in another line to the same place, which holds a reference to this connection while it reads it; and whoever is making the connection,
 * before anyone else can find it.
 *
 * When the reader stops, `pass_reading` wakes the next: a stream's task waiting on this connection, or else one waiting in its line, or else one in its line
 * that reads another connection, which comes back; and only if someone is waiting and a place can come free here, one parked in another line to the same
 * place, or else one there that's reading something else. Every way a connection comes to have no reader goes through it, and so does a stream opened for
 * a body made a piece at a time, whose task goes back to making the body.
 *
 * One waiting for a stream works out each time round what it reads: its own connection if nobody does, or else one nobody reads. All it keeps from one
 * time round to the next is the one it reads beside its own and when it's next to look at the rest. It waits on its channel only when its own connection
 * has a reader and no connection to the place is unread; otherwise it's on a socket, and `rouse` reaches it there too. When it leaves the line it passes
 * its own connection on if nobody reads it, then offers whatever nobody reads to whoever's still in line, as it may have been the one woken to read that.
 *
 * What keeps a connection alive while it's read: a waiter holds a reference to its own from joining the line, to the one it reads beside from taking it to
 * `leave_beside`, and to each it looks at for the length of the look. `c->reads` is set only for one `pump`. An idle connection has no streams, so it's
 * never one nobody reads, and only `settle` makes one idle, which it doesn't while someone reads it.
 */

/* Parks until `wake`, the deadline, or being cancelled. Being woken says nothing about why, so whoever parks looks again. */
static Moved park(FetchWaiter *w, uint64_t deadline) {
    if (sl_unwinding) return MOVED_CANCELLED;
    const uint64_t now = sl_now_ns();
    if (deadline && now >= deadline) return MOVED_TIMEOUT;
    if (!w->wake) w->wake = sl_chan_new(1, 1, wake_drop);
    char token;
    w->parked = true;
    /* A request with no limit on its time has a deadline of UINT64_MAX, which as a wait in nanoseconds would be negative, and no wait at all. */
    (void)sl_chan_recv_within(w->wake, &token, deadline && deadline - now <= (uint64_t)INT64_MAX ? (int64_t)(deadline - now) : INT64_MAX);
    w->parked = false;
    if (sl_unwinding) return MOVED_CANCELLED;
    return deadline && sl_now_ns() >= deadline ? MOVED_TIMEOUT : MOVED_DATA;
}

static void wake(FetchWaiter *w) {
    if (!w->parked) return;
    const char token = 1;
    /* Also from a task that's being cancelled, as one unwinding out of a request can be what lets another go, such as the first in line giving up a
     * stream kept for it, and a channel refuses even a send that doesn't wait from a task that's being cancelled. */
    SlDefer held = sl_defer_begin();
    (void)sl_chan_try_send(w->wake, &token);
    sl_defer_end(held);
}

/* Something has happened on a stream, which whichever of its tasks is waiting looks at: the one reading its answer, and the one sending a body alongside.
 * One of them can be reading the connection for everyone, waiting on the socket, where no channel reaches: when what happened wasn't its own reading, such
 * as the other task failing and resetting the stream, or reading frames while it waited, it's woken there, and its `pump` sees what it was waiting for. */
static void notify(H2Stream *s) {
    FetchCall *c = s->call;
    H2Conn *h = s->conn;
    c->waiter.changed = c->sender.changed = true;
    wake(&c->waiter);
    wake(&c->sender);
    if (h->reader && !h->reading && (h->reader == &c->waiter || h->reader == &c->sender) && !h->forked) sl_fd_wake(sl_fd_thread(), h->base->fd, false, sl_fd_epoch(h->base->fd));
}

/* As many streams as the server allows at once, and never more than this end's own limit, which bounds what streams that nobody reads can hold. */
static int stream_limit(const H2Conn *h) { return h->peer.max_streams < MAX_STREAMS ? (int)h->peer.max_streams : MAX_STREAMS; }

/* Whether it can have another stream at all, as many as are going. */
static bool takes_streams(const H2Conn *h) { return !h->dead && !h->goaway && !h->draining && h->next_id < 0x7ffffff0; }

/* Wakes a request waiting for a stream, which may be reading a connection for everyone, waiting on its socket: the one it waits on, or another to the same
 * place (see `wait_for_stream`). */
static void rouse(FetchCall *c) {
    c->waiter.changed = true;
    wake(&c->waiter);
    const H2Conn *r = c->reads;
    if (r && r->reader == &c->waiter && !r->reading && !r->forked) sl_fd_wake(sl_fd_thread(), r->base->fd, false, sl_fd_epoch(r->base->fd));
}

/* A stream that holds its place for as long as it goes: its head is in and it has no limit on its time, as an event stream's or a gRPC call's that streams. */
static bool endless(const H2Stream *s) { return s->headed && s->call->finish_by == UINT64_MAX; }

/* A streamed answer with its head in, which only the task that asked reads: while that task waits for another stream, this one can't end. */
static bool held_by(const H2Stream *s, const void *task) { return s->call->streaming && s->headed && s->call->task == task; }

/* Whether `task`, finding no room here, waits for some: only while a place will come free, so not once the connection takes no more streams, nor while its
 * limit is none, which a server can say at any time, nor while every stream on it is endless, which waiting behind would be for ever, or an answer that task
 * would have to read itself. A place kept for someone woken to take it counts as one that comes free. Otherwise a request goes elsewhere, a new connection if
 * there's no other, and so does what's waiting already. With no task, it's whether anyone would. */
static bool worth_waiting(const H2Conn *h, const void *task) {
    if (!takes_streams(h) || stream_limit(h) == 0) return false;
    if (h->handed > 0) return true;
    for (const H2Stream *s = h->streams; s; s = s->next) {
        if (!endless(s) && !(task ? held_by(s, task) : s->call->streaming && s->headed)) return true;
    }
    return false;
}

static bool same_conn_place(const H2Conn *a, const H2Conn *b) {
    return a->base->port == b->base->port && a->base->tls_config == b->base->tls_config && strcmp(a->base->host, b->base->host) == 0;
}

/* Who has waited longest for a stream to the place `h` goes to, on whichever of that place's connections it waits: each line is in ticket order, so it's
 * the first of one of them. */
static FetchCall *oldest_waiting(const H2Conn *h, H2Conn **on) {
    FetchCall *oldest = NULL;
    for (H2Conn *o = busy.first; o; o = o->next) {
        if (o->queue && (!oldest || o->queue->ticket < oldest->ticket) && same_conn_place(o, h)) {
            oldest = o->queue;
            *on = o;
        }
    }
    return oldest;
}

static void unqueue(H2Conn *h, FetchCall *c);

/*
 * The requests waiting for a stream, first come first served across all of a place's connections: each place free on this one is kept for whoever has
 * waited longest for one there, wherever it waits, and it's woken to take it. Then what waits here and can't any more is woken to look elsewhere. It's called
 * wherever room can appear or waiting can stop being worth it: a stream ending, SETTINGS, GOAWAY, the connection dying, a kept stream that isn't taken, a
 * stream losing its limit on time, and a new connection's first stream.
 */
static void hand_out(H2Conn *h) {
    /* Not a connection still being made, whose first place is for whoever is making it; its first stream hands out the rest. */
    while (h->listed && takes_streams(h) && h->live + h->handed < stream_limit(h)) {
        H2Conn *on = NULL;
        FetchCall *c = oldest_waiting(h, &on);
        if (!c) break;
        unqueue(on, c);
        c->handed = true;
        h->handed++;
        /* Kept here for one waiting on another, which takes a reference of this one's for `h2_find`, and keeps its own until it's done waiting. */
        if (on != h) {
            h->refs++;
            c->queued_on = h;
        }
        rouse(c);
    }
    if (!h->queue || worth_waiting(h, NULL)) return;
    for (FetchCall *c = h->queue, *next; c; c = next) {
        next = c->next_waiting;
        if (worth_waiting(h, c->task)) continue;
        unqueue(h, c);
        c->queued_on = NULL;
        rouse(c);
    }
}

static void unqueue(H2Conn *h, FetchCall *c) {
    FetchCall *before = NULL;
    for (FetchCall *at = h->queue; at; before = at, at = at->next_waiting) {
        if (at != c) continue;
        if (before) {
            before->next_waiting = c->next_waiting;
        } else {
            h->queue = c->next_waiting;
        }
        if (h->queue_last == c) h->queue_last = before;
        break;
    }
    c->next_waiting = NULL;
}

static void list_busy(H2Conn *h) {
    after_fork();
    h->listed = true;
    h->idle = false;
    h->prev = NULL;
    h->next = busy.first;
    if (busy.first) busy.first->prev = h;
    busy.first = h;
}

static void unlist(H2Conn *h) {
    if (!h->listed) return;
    h->listed = false;
    if (h->prev) {
        h->prev->next = h->next;
    } else if (busy.first == h) {
        busy.first = h->next;
    }
    if (h->next) h->next->prev = h->prev;
    h->prev = h->next = NULL;
}

static void unref(H2Conn *h) {
    if (--h->refs > 0) return;
    FetchConn *base = h->base;
    const bool forked = h->forked;
    sl_hpack_decoder_free(&h->decoder);
    sl_hpack_encoder_free(&h->encoder);
    sl_h2_block_free(&h->block);
    free(h->out);
    free(h);
    base->h2 = NULL;
    if (forked) {
        /* The descriptor is the parent's, and so is saying the session's over. */
        if (base->tls) sl_fetch_tls_ops->close(base->tls);
        free(base->host);
        free(base->buf);
        free(base);
    } else {
        sl_fetch_conn_destroy(base);
    }
}

static char *out_room(H2Conn *h, size_t want) {
    if (h->out_pos > 0 && h->out_pos == h->out_len) h->out_pos = h->out_len = 0;
    if (h->out_len + want > h->out_cap) {
        if (h->out_pos > 0) {
            memmove(h->out, h->out + h->out_pos, h->out_len - h->out_pos);
            h->out_len -= h->out_pos;
            h->out_pos = 0;
        }
        if (h->out_len + want > h->out_cap) {
            size_t cap = h->out_cap ? h->out_cap : 4096;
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

static void die(H2Conn *h, int64_t kind, const char *why, uint32_t code);

/* The socket itself, for a connection without TLS, said as TLS would say it. A write can take less than it was given, which `*piece` says. */
static FetchTlsIo plain_write(int fd, const char *from, size_t *piece) {
    for (;;) {
        const ssize_t wrote = sl_io_write(fd, from, *piece);
        if (wrote > 0) {
            *piece = (size_t)wrote;
            return FETCH_TLS_DONE;
        }
        if (wrote < 0 && errno == EINTR) continue;
        return wrote < 0 && errno == EAGAIN ? FETCH_TLS_WANT_WRITE : FETCH_TLS_EOF;
    }
}

static FetchTlsIo plain_read(int fd, char *into, size_t room, size_t *got, bool *empty) {
    for (;;) {
        const ssize_t read_now = sl_io_read(fd, into, room);
        if (read_now > 0) {
            *got = (size_t)read_now;
            *empty = (size_t)read_now < room;
            return FETCH_TLS_DONE;
        }
        if (read_now < 0 && errno == EINTR) continue;
        return read_now < 0 && errno == EAGAIN ? FETCH_TLS_WANT_READ : FETCH_TLS_EOF;
    }
}

/* As much as the socket takes now. True if that was all of it. */
static bool write_out(H2Conn *h) {
    if (h->forked) return false;
    while (h->out_pos < h->out_len) {
        /* A write that couldn't finish has to be tried again with as much as it was given. */
        size_t piece = h->tls_retry ? h->tls_retry : h->out_len - h->out_pos;
        if (!h->tls_retry && piece > BURST_BYTES) piece = BURST_BYTES;
        char why[sizeof h->dead_why];
        const FetchTlsIo wrote = h->base->tls ? sl_fetch_tls_ops->write(h->base->tls, h->out + h->out_pos, piece, why, sizeof why) : plain_write(h->base->fd, h->out + h->out_pos, &piece);
        if (wrote == FETCH_TLS_DONE) {
            h->out_pos += piece;
            h->out_sent += piece;
            h->tls_retry = 0;
            /* The last of what was said back has gone, whatever of anyone's body is still behind it. */
            if (h->out_sent >= h->reply_mark) h->reply_pending = 0;
            continue;
        }
        if (wrote == FETCH_TLS_WANT_READ || wrote == FETCH_TLS_WANT_WRITE) {
            h->tls_retry = piece;
            h->write_wants = wrote;
            return false;
        }
        /* Nothing more can go, and what's left is forgotten so that nothing tries. */
        h->out_sent += h->out_len - h->out_pos;
        h->out_pos = h->out_len = 0;
        if (wrote == FETCH_TLS_FAILED) {
            die(h, FETCH_TLS, why, H2_NO_ERROR);
        } else {
            die(h, FETCH_CLOSED, "the connection closed", H2_NO_ERROR);
        }
        return false;
    }
    h->out_pos = h->out_len = 0;
    h->reply_pending = 0;
    return true;
}

/* A reply to something the server sent. If the server isn't reading, these mustn't pile up. What counts is what hasn't reached the socket, and the buffer may never
 * be empty while bodies are going up, so it's measured by how far the writing has got. */
static void sent_reply(H2Conn *h, size_t size) {
    h->reply_mark = h->out_added;
    h->reply_pending += size;
    if (h->reply_pending > REPLY_LIMIT) die(h, FETCH_BROKEN, "it sent more than could be answered while reading none of the answers", H2_ENHANCE_YOUR_CALM);
}

/* Takes a stream off its connection, with how it ended, and wakes its tasks. The stream itself is its request's until the request lets go. Whatever is
 * making a body alongside the answer is stopped, as no more of it can go. */
static void finish(H2Stream *s, int done) {
    H2Conn *h = s->conn;
    for (H2Stream **at = &h->streams; *at; at = &(*at)->next) {
        if (*at != s) continue;
        *at = s->next;
        h->live--;
        break;
    }
    s->next = NULL;
    s->done = done;
    if (s->call->alongside) s->call->up_moved = MOVED_EOF;
    if (s->call->stop_sending) sl_cancel_cancel(s->call->stop_sending);
    notify(s);
    /* Its place goes to the first request waiting for one. */
    hand_out(h);
}

static void reset_stream(H2Stream *s, uint32_t code) {
    if (s->done) return;
    /* No more than the connection's window can have been on its way at once, however many streams have been reset, so the allowance is never more. */
    if (s->recv_window > 0) s->conn->after_reset += s->recv_window;
    if (s->conn->after_reset > CONN_WINDOW) s->conn->after_reset = CONN_WINDOW;
    queue_u32(s->conn, H2_RST_STREAM, s->id, code);
    finish(s, DONE_FAILED);
}

/* One stream's own failure, which the connection carries on past. */
static void fail_stream(H2Stream *s, int64_t kind, const char *why, uint32_t code) {
    if (s->done) return;
    sl_fetch_say(s->call, kind, why);
    H2Conn *h = s->conn;
    reset_stream(s, code);
    sent_reply(h, H2_FRAME_HEAD + 4);
}

/* The connection's over, for everyone on it. A stream that's heard nothing on a connection that only closed is the one case that can be tried again, by fetch.c's rule. */
static void die(H2Conn *h, int64_t kind, const char *why, uint32_t code) {
    if (h->dead) return;
    h->dead = true;
    h->dead_kind = kind;
    snprintf(h->dead_why, sizeof h->dead_why, "%s", why);
    if (code != H2_NO_ERROR) {
        uint8_t payload[8] = {0, 0, 0, 0, (uint8_t)(code >> 24), (uint8_t)(code >> 16), (uint8_t)(code >> 8), (uint8_t)code};
        queue_frame(h, H2_GOAWAY, 0, 0, payload, sizeof payload);
        (void)write_out(h);
    }
    while (h->streams) {
        H2Stream *s = h->streams;
        if (kind == FETCH_CLOSED && !s->heard) {
            finish(s, DONE_STALE);
            continue;
        }
        sl_fetch_say(s->call, kind, kind == FETCH_CLOSED ? "the connection closed in the middle of the response" : why);
        finish(s, DONE_FAILED);
    }
    /* What waited for a stream here was never sent, so it goes elsewhere. */
    hand_out(h);
    /* Whoever's reading is parked on the socket, where no channel reaches. A failure that came from writing needn't make it readable, and this does. */
    if (h->reader && !h->forked) sl_io_shutdown(h->base->fd, SHUT_RDWR);
    if (h->listed) {
        unlist(h);
        unref(h);
    }
}

/* A frame that did nothing for anyone. A few of those are a server keeping its connection alive, as PINGs on a long stream are, and a thousand in a second with
 * nothing useful between them are a flood, as http_h2.c has it. */
static void nuisance(H2Conn *h) {
    const uint64_t now = sl_now_ns();
    if (now - h->nuisance_at > 1000000000ull) {
        h->nuisance = 0;
        h->nuisance_at = now;
    }
    if (++h->nuisance > NUISANCE_LIMIT) die(h, FETCH_BROKEN, "it sent a thousand frames in a second that did nothing", H2_ENHANCE_YOUR_CALM);
}

static H2Stream *stream_of(H2Conn *h, uint32_t id) {
    for (H2Stream *s = h->streams; s; s = s->next) {
        if (s->id == id) return s;
    }
    return NULL;
}

/* The end of a response. */
static void end_stream(H2Stream *s) {
    if (s->has_length && !s->no_body && s->received != s->expected) {
        fail_stream(s, FETCH_BROKEN, "its body ended before it was as long as its `content-length` said", H2_PROTOCOL_ERROR);
        return;
    }
    /* A response that's complete before all of the request has gone means the rest isn't wanted. */
    if (!s->sent_end) {
        queue_u32(s->conn, H2_RST_STREAM, s->id, H2_NO_ERROR);
        sent_reply(s->conn, H2_FRAME_HEAD + 4);
        if (s->done) return;
    }
    finish(s, DONE_OK);
}

static void give_back(H2Conn *h, H2Stream *s, int64_t size) {
    s->unacked += size;
    if (s->done || s->unacked < STREAM_WINDOW / 2) return;
    queue_u32(h, H2_WINDOW_UPDATE, s->id, (uint32_t)s->unacked);
    s->recv_window += s->unacked;
    s->unacked = 0;
    sent_reply(h, H2_FRAME_HEAD + 4);
}

static void on_data(H2Conn *h, const H2Frame *f, const uint8_t *payload) {
    /* The connection's window counts all of a frame, padding too, for any stream, and it's given back as it comes: what holds a slow reader back is its stream's. */
    h->recv_window -= f->length;
    if (h->recv_window < 0) {
        die(h, FETCH_BROKEN, "it sent more than the connection's window allowed", H2_FLOW_CONTROL_ERROR);
        return;
    }
    h->unacked += f->length;
    if (h->unacked >= CONN_WINDOW / 2) {
        queue_u32(h, H2_WINDOW_UPDATE, 0, (uint32_t)h->unacked);
        h->recv_window += h->unacked;
        h->unacked = 0;
        sent_reply(h, H2_FRAME_HEAD + 4);
        if (h->dead) return;
    }
    const uint8_t *content;
    size_t len;
    const char *why;
    if (!sl_h2_frame_content(f, payload, &content, &len, &why)) {
        die(h, FETCH_BROKEN, why, H2_PROTOCOL_ERROR);
        return;
    }
    H2Stream *s = stream_of(h, f->stream);
    if (!s) {
        /* For a stream that's been reset or has ended, which is what was already on its way. What a reset stream's window allowed is let through. */
        if (f->length > 0 && h->after_reset >= (int64_t)f->length) {
            h->after_reset -= f->length;
            return;
        }
        nuisance(h);
        return;
    }
    FetchCall *c = s->call;
    const bool ends = f->flags & H2_END_STREAM;
    s->heard = true;
    s->recv_window -= f->length;
    if (s->recv_window < 0) {
        fail_stream(s, FETCH_BROKEN, "it sent more than the stream's window allowed", H2_FLOW_CONTROL_ERROR);
        return;
    }
    if (!s->headed) {
        fail_stream(s, FETCH_BROKEN, "it sent a body before any headers", H2_PROTOCOL_ERROR);
        return;
    }
    if (len == 0 && !ends) {
        nuisance(h);
        if (h->dead) return;
    } else {
        h->nuisance = 0;
    }
    if (len > 0 && s->no_body) {
        fail_stream(s, FETCH_BROKEN, "it sent a body with a response that can't have one", H2_PROTOCOL_ERROR);
        return;
    }
    s->received += (int64_t)len;
    if (s->has_length && s->received > s->expected) {
        fail_stream(s, FETCH_BROKEN, "it sent more than its `content-length` said", H2_PROTOCOL_ERROR);
        return;
    }
    if (c->streaming) {
        c->streamed += len;
        if (c->streamed > (uint64_t)c->max_body) {
            fail_stream(s, FETCH_TOO_LARGE_BODY, "", H2_CANCEL);
            return;
        }
        if (len > 0) {
            if (s->queue_pos == s->queue_len) s->queue_pos = s->queue_len = 0;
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
            notify(s);
        }
        /* Padding is nobody's to read, and the rest is given back as `next` takes it. */
        if (!ends) give_back(h, s, (int64_t)(f->length - len));
    } else {
        if (len > 0) {
            if (!sl_fetch_body_room(c, len)) {
                reset_stream(s, H2_CANCEL);
                sent_reply(h, H2_FRAME_HEAD + 4);
                return;
            }
            memcpy(c->body + c->body_len, content, len);
            c->body_len += len;
        }
        if (!ends) give_back(h, s, f->length);
    }
    if (ends && !h->dead && !s->done) end_stream(s);
}

/* A header block's fields, as the lines of a head that fetch.c already knows how to look through, and what `sl_h2_check_field` and the rules for a response make of them. */
typedef struct Fields {
    bool wanted, trailers, too_big, any_plain, has_length;
    const char *wrong;
    int status;
    int64_t length;
    size_t limit, size;
    char *lines;
    size_t len, cap;
} Fields;

static void on_field(void *arg, const char *name, size_t name_len, const char *value, size_t value_len) {
    Fields *fields = arg;
    if (!fields->wanted || fields->wrong || fields->too_big) return;
    /* As RFC 9113 counts a header list, which is how this client's SETTINGS_MAX_HEADER_LIST_SIZE is meant. */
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
        } else if (name_len != 7 || memcmp(name, ":status", 7) != 0) {
            fields->wrong = "it has a pseudo-header that a response can't have";
        } else if (fields->status) {
            fields->wrong = "it has two `:status`";
        } else if (value_len != 3 || value[0] < '1' || value[0] > '9' || value[1] < '0' || value[1] > '9' || value[2] < '0' || value[2] > '9') {
            fields->wrong = "its status isn't a number from 100 to 999";
        } else {
            fields->status = (value[0] - '0') * 100 + (value[1] - '0') * 10 + (value[2] - '0');
        }
        return;
    }
    fields->any_plain = true;
    if (!fields->trailers && name_len == 14 && memcmp(name, "content-length", 14) == 0) {
        if (value_len == 0 || value_len > 18) {
            fields->wrong = "its `content-length` isn't a number that makes sense";
            return;
        }
        int64_t parsed = 0;
        for (size_t i = 0; i < value_len; i++) {
            if (value[i] < '0' || value[i] > '9') {
                fields->wrong = "its `content-length` isn't a number that makes sense";
                return;
            }
            parsed = parsed * 10 + (value[i] - '0');
        }
        if (fields->has_length && parsed != fields->length) {
            fields->wrong = "it has two different values for `content-length`";
            return;
        }
        fields->has_length = true;
        fields->length = parsed;
    }
    const size_t need = fields->len + name_len + value_len + 4;
    if (need > fields->cap) {
        size_t cap = fields->cap ? fields->cap : 512;
        while (cap < need) cap *= 2;
        char *grown = realloc(fields->lines, cap);
        if (!grown) abort();
        fields->lines = grown;
        fields->cap = cap;
    }
    char *to = fields->lines + fields->len;
    memcpy(to, name, name_len);
    memcpy(to + name_len, ": ", 2);
    memcpy(to + name_len + 2, value, value_len);
    memcpy(to + name_len + 2 + value_len, "\r\n", 2);
    fields->len = need;
}

/* A whole header block, for a stream that may have gone. It's decoded either way, as the table has to see every block. */
static void on_block(H2Conn *h) {
    H2Stream *s = stream_of(h, h->block.stream);
    const bool ends = h->block.ends_stream;
    Fields fields = {.wanted = s != NULL, .trailers = s && s->headed, .limit = s ? (size_t)s->call->max_head : 0};
    const char *broken = sl_hpack_decode(&h->decoder, h->block.bytes, h->block.len, on_field, &fields);
    sl_h2_block_reset(&h->block);
    if (broken) {
        free(fields.lines);
        die(h, FETCH_BROKEN, broken, H2_COMPRESSION_ERROR);
        return;
    }
    if (!s) {
        nuisance(h);
        return;
    }
    FetchCall *c = s->call;
    s->heard = true;
    h->nuisance = 0;
    if (fields.too_big) {
        fail_stream(s, FETCH_TOO_LARGE_HEAD, "", H2_CANCEL);
    } else if (fields.wrong) {
        fail_stream(s, FETCH_BROKEN, fields.wrong, H2_PROTOCOL_ERROR);
    } else if (fields.trailers) {
        /* Kept as the head's lines are, for `sl_fetch_trailers`. */
        if (ends) {
            free(c->trailers);
            c->trailers = fields.lines;
            c->trailers_len = fields.len;
            fields.lines = NULL;
            end_stream(s);
        } else {
            fail_stream(s, FETCH_BROKEN, "it sent headers twice for one response", H2_PROTOCOL_ERROR);
        }
    } else if (!fields.status) {
        fail_stream(s, FETCH_BROKEN, "its response has no `:status`", H2_PROTOCOL_ERROR);
    } else if (fields.status == 101) {
        fail_stream(s, FETCH_BROKEN, "it wants to switch protocols, which HTTP/2 has no way to", H2_PROTOCOL_ERROR);
    } else if (fields.status < 200) {
        /* `100 Continue` and the like say more's to come. */
        if (ends) {
            fail_stream(s, FETCH_BROKEN, "an interim response was the end of its stream", H2_PROTOCOL_ERROR);
        } else if (++s->interim > MAX_INTERIM) {
            fail_stream(s, FETCH_BROKEN, "it sent too many interim responses", H2_PROTOCOL_ERROR);
        }
    } else {
        c->head = (FetchHead){.status = fields.status, .has_length = fields.has_length, .content_length = fields.length, .keep_alive = true};
        sl_release(c->head_text);
        c->head_text = sl_string_copy_valid(fields.lines ? fields.lines : "", (int64_t)fields.len);
        c->responded = true;
        c->was_h2 = true;
        s->headed = true;
        /* A library's stream that can go on for ever has `timeout` until its head is in, and then none, whether or not anyone has asked for the head yet. */
        if (c->open_ended) {
            c->finish_by = UINT64_MAX;
            /* Which can leave nothing on the connection that will free a place, and then what waits goes elsewhere. */
            hand_out(s->conn);
        }
        s->no_body = c->is_head || fields.status == 204 || fields.status == 304;
        s->has_length = fields.has_length;
        s->expected = fields.length;
        if (fields.has_length && !s->no_body && fields.length > c->max_body) {
            fail_stream(s, FETCH_TOO_LARGE_BODY, "", H2_CANCEL);
        } else if (ends) {
            end_stream(s);
        } else if (c->streaming) {
            notify(s);
        }
    }
    free(fields.lines);
}

static void on_headers(H2Conn *h, const H2Frame *f, const uint8_t *payload) {
    const uint8_t *content = payload;
    size_t len = f->length;
    const char *why;
    if (f->type == H2_HEADERS && !sl_h2_frame_content(f, payload, &content, &len, &why)) {
        die(h, FETCH_BROKEN, why, H2_PROTOCOL_ERROR);
        return;
    }
    H2Stream *s = stream_of(h, f->stream);
    /* The block before decompressing has a limit too, twice what it may come to, which no block within that comes near, as a field counts for 32 bytes more
     * than it is and takes a few more on the wire at most. Past that there's no knowing what the table should hold. */
    const int64_t max_head = s ? s->call->max_head : h->max_head;
    const size_t limit = max_head > (int64_t)(SIZE_MAX / 4) ? SIZE_MAX / 2 : (size_t)max_head * 2 + 1024;
    const H2BlockStep step = sl_h2_block_add(&h->block, f, content, len, limit);
    if (step == H2_BLOCK_TOO_LONG) {
        if (s) fail_stream(s, FETCH_TOO_LARGE_HEAD, "", H2_CANCEL);
        die(h, FETCH_BROKEN, "it sent a header block too big to take in, for another request on the same connection", H2_ENHANCE_YOUR_CALM);
    } else if (step == H2_BLOCK_DONE) {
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
    /* Only a client can turn pushing on, so a server that says it does is refused, as RFC 9113 6.5.2 has it. h2.c reads SETTINGS for either end, so it's
     * looked at here. */
    h->peer.enable_push = 0;
    const uint32_t wrong = sl_h2_read_settings(payload, f->length, &h->peer, &why);
    if (wrong) {
        die(h, FETCH_BROKEN, why, wrong);
        return;
    }
    if (h->peer.enable_push) {
        die(h, FETCH_BROKEN, "its SETTINGS turn on ENABLE_PUSH, which only a client can", H2_PROTOCOL_ERROR);
        return;
    }
    /* Every stream's window moves by as much as the starting one did, which can take one below zero. */
    const int64_t change = (int64_t)h->peer.window - before;
    for (H2Stream *s = h->streams; s && change; s = s->next) {
        s->send_window += change;
        if (s->send_window > H2_MAX_WINDOW) {
            die(h, FETCH_BROKEN, "its SETTINGS took a stream's window past the most there can be", H2_FLOW_CONTROL_ERROR);
            return;
        }
        if (change > 0 && s->wants_window) notify(s);
    }
    sl_hpack_encoder_limit(&h->encoder, h->peer.table_size);
    queue_frame(h, H2_SETTINGS, H2_ACK, 0, NULL, 0);
    sent_reply(h, H2_FRAME_HEAD);
    if (h->peer_seen) nuisance(h);
    h->peer_seen = true;
    /* A limit on streams that's higher now lets more of what's waiting go, and a lower one holds them until enough have ended. Either way the acknowledgement
     * is ahead of any stream they start. */
    hand_out(h);
}

static void on_goaway(H2Conn *h, const uint8_t *payload) {
    const uint32_t last = ((uint32_t)payload[0] << 24 | (uint32_t)payload[1] << 16 | (uint32_t)payload[2] << 8 | payload[3]) & 0x7fffffff;
    const uint32_t code = (uint32_t)payload[4] << 24 | (uint32_t)payload[5] << 16 | (uint32_t)payload[6] << 8 | payload[7];
    if (h->goaway && last > h->last_id) {
        die(h, FETCH_BROKEN, "it said goodbye twice, and the second took back what the first said it wouldn't do", H2_PROTOCOL_ERROR);
        return;
    }
    h->goaway = true;
    h->last_id = last;
    /* What's above that was never looked at, so it can go somewhere else. Below it, a stream carries on to its end. */
    for (H2Stream *s = h->streams, *next; s; s = next) {
        next = s->next;
        if (s->id <= last) continue;
        if (s->heard) {
            char why[96];
            snprintf(why, sizeof why, "the server said goodbye in the middle of the response, with %s", sl_h2_error_name(code));
            sl_fetch_say(s->call, FETCH_CLOSED, why);
            finish(s, DONE_FAILED);
        } else {
            finish(s, DONE_AGAIN);
        }
    }
    /* No more streams start here, so what waits for one goes elsewhere. */
    hand_out(h);
}

static void on_reset(H2Conn *h, const H2Frame *f, const uint8_t *payload) {
    const uint32_t code = (uint32_t)payload[0] << 24 | (uint32_t)payload[1] << 16 | (uint32_t)payload[2] << 8 | payload[3];
    H2Stream *s = stream_of(h, f->stream);
    if (!s) {
        nuisance(h);
        return;
    }
    /* REFUSED_STREAM means the server did nothing with it, which is only believed of a stream it has said nothing else about. */
    if (code == H2_REFUSED_STREAM && !s->heard) {
        finish(s, DONE_AGAIN);
        return;
    }
    /* And this is it saying the same, with where to take it. */
    if (code == H2_HTTP_1_1_REQUIRED && !s->heard) {
        finish(s, DONE_HTTP1);
        return;
    }
    char why[96];
    snprintf(why, sizeof why, "the server reset the stream, with %s", sl_h2_error_name(code));
    sl_fetch_say(s->call, FETCH_CLOSED, why);
    finish(s, DONE_FAILED);
}

static void on_window(H2Conn *h, const H2Frame *f, const uint8_t *payload) {
    const uint32_t more = ((uint32_t)payload[0] << 24 | (uint32_t)payload[1] << 16 | (uint32_t)payload[2] << 8 | payload[3]) & 0x7fffffff;
    /* Giving back what a body used up is being told something, however many of these it takes: a server can answer every frame of an upload with one for the connection and
     * one for the stream, and say nothing else until it ends, with the last of them coming after the body has all gone. Past what's owed, it's one more frame that
     * does nothing. */
    H2Stream *about = f->stream ? stream_of(h, f->stream) : NULL;
    int64_t *owed = f->stream ? (about ? &about->owed : NULL) : &h->owed;
    if (owed && *owed > 0 && more > 0) {
        *owed = *owed > (int64_t)more ? *owed - (int64_t)more : 0;
        h->nuisance = 0;
    } else {
        nuisance(h);
        if (h->dead) return;
    }
    if (f->stream == 0) {
        if (more == 0) {
            die(h, FETCH_BROKEN, "it sent a WINDOW_UPDATE of nothing", H2_PROTOCOL_ERROR);
            return;
        }
        h->send_window += more;
        if (h->send_window > H2_MAX_WINDOW) {
            die(h, FETCH_BROKEN, "it took the connection's window past the most there can be", H2_FLOW_CONTROL_ERROR);
            return;
        }
        for (H2Stream *s = h->streams; s; s = s->next) {
            if (s->wants_window) notify(s);
        }
        return;
    }
    H2Stream *s = about;
    if (!s) return;
    if (more == 0) {
        fail_stream(s, FETCH_BROKEN, "it sent a WINDOW_UPDATE of nothing", H2_PROTOCOL_ERROR);
        return;
    }
    s->send_window += more;
    if (s->send_window > H2_MAX_WINDOW) {
        fail_stream(s, FETCH_BROKEN, "it took a stream's window past the most there can be", H2_FLOW_CONTROL_ERROR);
        return;
    }
    if (s->wants_window) notify(s);
}

static void on_frame(H2Conn *h, const H2Frame *f, const uint8_t *payload) {
    if (!sl_h2_block_allows(&h->block, f)) {
        die(h, FETCH_BROKEN, f->type == H2_CONTINUATION ? "it sent a CONTINUATION with no header block to carry on" : "it sent something else in the middle of a header block", H2_PROTOCOL_ERROR);
        return;
    }
    if (!h->peer_seen && (f->type != H2_SETTINGS || (f->flags & H2_ACK))) {
        die(h, FETCH_BROKEN, "the first thing it sent wasn't its SETTINGS", H2_PROTOCOL_ERROR);
        return;
    }
    /* A stream this end never opened: the server's own, which are even and need a push that's been turned off, or one that's still to come. */
    const bool for_stream = f->type == H2_DATA || f->type == H2_HEADERS || f->type == H2_RST_STREAM || f->type == H2_CONTINUATION || (f->type == H2_WINDOW_UPDATE && f->stream != 0);
    if (for_stream && (f->stream % 2 == 0 || f->stream >= h->next_id)) {
        die(h, FETCH_BROKEN, "it sent a frame for a stream that was never opened", H2_PROTOCOL_ERROR);
        return;
    }
    switch (f->type) {
    case H2_DATA: on_data(h, f, payload); break;
    case H2_HEADERS:
    case H2_CONTINUATION: on_headers(h, f, payload); break;
    case H2_RST_STREAM: on_reset(h, f, payload); break;
    case H2_SETTINGS: on_settings(h, f, payload); break;
    case H2_PUSH_PROMISE: die(h, FETCH_BROKEN, "it pushed a response, having been told not to", H2_PROTOCOL_ERROR); break;
    case H2_PING:
        if (!(f->flags & H2_ACK)) {
            queue_frame(h, H2_PING, H2_ACK, 0, payload, 8);
            sent_reply(h, H2_FRAME_HEAD + 8);
        }
        if (!h->dead) nuisance(h);
        break;
    case H2_GOAWAY: on_goaway(h, payload); break;
    case H2_WINDOW_UPDATE: on_window(h, f, payload); break;
    default: nuisance(h); break; /* PRIORITY, which RFC 9113 says to ignore, and what nobody knows */
    }
}

/*
 * Reads what's arrived and hands it out, until at least one frame has been. With `may_park` it waits for more, as long as `deadline` allows; without it, it returns
 * MOVED_EOF when there's nothing to read now. A failed connection is MOVED_DATA, as everyone on it has been told.
 */
static Moved pump(H2Conn *h, uint64_t deadline, bool may_park) {
    FetchConn *base = h->base;
    for (;;) {
        /* Here, and not only before waiting: what keeps finding something to read never waits, so nothing else would hold it to its limit. */
        if (may_park && sl_now_ns() >= deadline) return MOVED_TIMEOUT;
        /* Something can have happened for the one this is reading for while it waited, by another task's doing: see `notify`. */
        if (may_park && h->reader && h->reader->changed) return MOVED_DATA;
        bool any = false;
        h->reading = may_park;
        while (!h->dead) {
            H2Frame f;
            uint32_t code = 0;
            const char *why = NULL;
            const uint8_t *at = (const uint8_t *)base->buf + base->pos;
            /* Without TLS nothing was agreed first, and a server that only speaks HTTP/1.1 answers the preface in it. */
            if (!h->peer_seen && !base->tls && base->len - base->pos >= 5 && memcmp(at, "HTTP/", 5) == 0) {
                die(h, FETCH_BROKEN, "it answered HTTP/2's preface in HTTP/1.1, so it doesn't speak HTTP/2 without TLS: a client without `plain: fetch.http2()` asks in HTTP/1.1", H2_NO_ERROR);
                break;
            }
            const int64_t size = sl_h2_next_frame(at, base->len - base->pos, H2_DEFAULT_FRAME, &f, &code, &why);
            if (size == 0) break;
            if (size < 0) {
                die(h, FETCH_BROKEN, why, code);
                break;
            }
            on_frame(h, &f, at + H2_FRAME_HEAD);
            base->pos += (size_t)size;
            any = true;
        }
        h->reading = false;
        if (h->dead) return MOVED_DATA;
        if (any) {
            if (h->out_len > h->out_pos && !h->flusher) (void)write_out(h);
            return MOVED_DATA;
        }
        if (!h->acked && sl_now_ns() >= h->ack_by) {
            die(h, FETCH_BROKEN, "it never acknowledged this client's SETTINGS", H2_SETTINGS_TIMEOUT);
            return MOVED_DATA;
        }
        /* Without waiting, it's read whatever was last found, as nobody's been told about anything that came since. */
        if (base->must_wait && may_park) {
            h->burst = 0;
            uint64_t until = !h->acked && h->ack_by < deadline ? h->ack_by : deadline;
            /* What's waiting to be written with nobody waiting to write it, such as more window that the server may be waiting for before it sends anything else: it's
             * tried here, and if the socket's still full, tried again every so often, as one task can't wait for a socket both ways. */
            /* Someone else waiting to write can give up before it's all gone, and couldn't tell this, so that's looked at again too. */
            bool stuck = h->flusher != NULL && h->out_len > h->out_pos;
            if (h->out_len > h->out_pos && !h->flusher) {
                stuck = !write_out(h);
                if (h->dead) return MOVED_DATA;
            }
            const uint64_t now = sl_now_ns();
            if (stuck && now + WRITER_LOOKS_MS * 1000000ull < until) until = now + WRITER_LOOKS_MS * 1000000ull;
            const SlFdWait waited = sl_fd_wait(base->fd, false, until);
            if (waited == SL_FD_CANCELLED) return MOVED_CANCELLED;
            if (waited == SL_FD_TIMEOUT) continue;
            base->must_wait = false;
        }
        if (base->pos > 0) {
            memmove(base->buf, base->buf + base->pos, base->len - base->pos);
            base->len -= base->pos;
            base->pos = 0;
        }
        size_t got = 0;
        bool empty = false;
        char why[sizeof h->dead_why];
        switch (base->tls ? sl_fetch_tls_ops->read(base->tls, base->buf + base->len, base->cap - base->len, &got, &empty, why, sizeof why) : plain_read(base->fd, base->buf + base->len, base->cap - base->len, &got, &empty)) {
        case FETCH_TLS_DONE:
            base->len += got;
            base->must_wait = empty;
            h->heard_at = sl_now_ns();
            h->burst += got;
            /* A server with a lot to say doesn't get to keep every other task waiting for it. */
            if (may_park && h->burst >= BURST_BYTES) {
                h->burst = 0;
                sl_yield();
                if (sl_unwinding) return MOVED_CANCELLED;
            }
            break;
        case FETCH_TLS_WANT_READ:
            base->must_wait = true;
            if (!may_park) return MOVED_EOF;
            break;
        case FETCH_TLS_WANT_WRITE:
            /* Whoever's writing waits for that, and two can't. */
            if (!may_park) return MOVED_EOF;
            sl_sleep_ms(1);
            if (sl_unwinding) return MOVED_CANCELLED;
            break;
        case FETCH_TLS_FAILED: die(h, FETCH_TLS, why, H2_NO_ERROR); break;
        default: die(h, FETCH_CLOSED, "the connection closed", H2_NO_ERROR); break;
        }
    }
}

/* What's been said while nobody was reading, without waiting for any more. */
static void catch_up(H2Conn *h) {
    for (int i = 0; i < 16 && !h->dead; i++) {
        if (pump(h, 0, false) != MOVED_DATA) break;
    }
}

/* Whether a place can come free on `h` with nobody to hear it: it has streams that can end, or a server that can say it allows more, and nobody's reading
 * it. Those streams' own tasks aren't waiting on it, or one would be, so it's left to whoever waits for a stream to the same place: see `wait_for_stream`. */
static bool unheard(const H2Conn *h) { return !h->reader && h->listed && h->live > 0 && takes_streams(h); }

/* Lets another task that's waiting for something to arrive do the reading: one on a stream, or one waiting for a stream, here or, if a place can come free
 * here and nobody's waiting on this connection at all, on another to the same place. */
static void pass_reading(H2Conn *h) {
    for (H2Stream *s = h->streams; s; s = s->next) {
        FetchWaiter *both[2] = {&s->call->waiter, &s->call->sender};
        for (int i = 0; i < 2; i++) {
            if (both[i]->parked && !both[i]->draining) {
                wake(both[i]);
                return;
            }
        }
    }
    for (FetchCall *c = h->queue; c; c = c->next_waiting) { /* one waiting here for a stream, and parked */
        if (c->waiter.parked) {
            wake(&c->waiter);
            return;
        }
    }
    /* One waiting here can be reading another connection, and comes back to this one, which is where it waits. */
    for (FetchCall *c = h->queue; c; c = c->next_waiting) {
        if (c->reads && c->reads != h) {
            rouse(c);
            return;
        }
    }
    /* Nobody here: one waiting on another connection to the same place reads it, one that's parked if there is one, or else one reading something else,
     * which looks again, and from then on looks at this every `LOOK_AROUND` if there's more than it can read. */
    if (!busy.waiting || !unheard(h)) return;
    FetchCall *reading = NULL;
    for (H2Conn *o = busy.first; o; o = o->next) {
        if (o == h || !o->queue || !same_conn_place(o, h)) continue;
        for (FetchCall *c = o->queue; c; c = c->next_waiting) {
            if (c->waiter.parked) {
                wake(&c->waiter);
                return;
            }
            if (!reading && c->reads) reading = c;
        }
    }
    if (reading) rouse(reading);
}

/* Until this stream has something the task waiting at `w` was waiting for. Whoever finds nobody reading does it, for everyone. */
static Moved await(H2Conn *h, H2Stream *s, FetchWaiter *w, uint64_t deadline) {
    Moved moved = MOVED_DATA;
    for (;;) {
        if (w->changed || s->done) {
            w->changed = false;
            moved = MOVED_DATA;
            break;
        }
        if (moved != MOVED_DATA) break;
        if (h->reader) {
            moved = park(w, deadline);
            continue;
        }
        h->reader = w;
        moved = pump(h, deadline, true);
        h->reader = NULL;
    }
    /* Whichever way this leaves, someone who's still waiting has to be awake to read, and whoever was woken to may have had what it wanted already. */
    if (!h->reader) pass_reading(h);
    return moved;
}

/* Until everything added up to `mark` has gone to the socket, or the stream it's for has ended, which a server can do before it's read all of a request, and after which
 * nothing on the connection would think to wake this. One task waits for the socket, and the rest wait for that one. */
static Moved flush_wait(H2Conn *h, FetchWaiter *w, const H2Stream *s, uint64_t mark, uint64_t deadline) {
    for (;;) {
        if (h->dead) return MOVED_GONE;
        if (h->out_sent >= mark || (s && s->done)) return MOVED_DATA;
        if (h->flusher) {
            w->draining = true;
            const Moved parked = park(w, deadline);
            w->draining = false;
            if (parked != MOVED_DATA) return parked;
            continue;
        }
        if (write_out(h)) continue;
        if (h->dead) return MOVED_GONE;
        const uint64_t now = sl_now_ns();
        if (now >= deadline) return MOVED_TIMEOUT;
        h->flusher = w;
        SlFdWait waited = SL_FD_READY;
        if (h->write_wants == FETCH_TLS_WANT_WRITE) {
            /* In short waits, to see that the connection's still there, and with nobody reading, to look at what's come in, as a server that's stopped reading until
             * it's been heard would otherwise wait forever. */
            uint64_t until = deadline;
            if (now + WRITER_LOOKS_MS * 1000000ull < until) until = now + WRITER_LOOKS_MS * 1000000ull;
            waited = sl_fd_wait(h->base->fd, true, until);
            if (waited == SL_FD_TIMEOUT && until != deadline) waited = SL_FD_READY;
        } else {
            sl_sleep_ms(1);
            if (sl_unwinding) waited = SL_FD_CANCELLED;
        }
        h->flusher = NULL;
        if (waited == SL_FD_READY && !h->reader && !h->dead) catch_up(h);
        for (H2Stream *s = h->streams; s; s = s->next) {
            if (s->call->waiter.draining) wake(&s->call->waiter);
            if (s->call->sender.draining) wake(&s->call->sender);
        }
        if (waited != SL_FD_READY) return waited == SL_FD_TIMEOUT ? MOVED_TIMEOUT : MOVED_CANCELLED;
    }
}

/* A connection nobody's on any more, or waiting for, goes back to being kept, or goes altogether if it can't have another stream. */
static void settle(H2Conn *h, const FetchCall *c) {
    if (h->dead || h->live > 0 || h->reader || h->flusher || !h->listed || h->queue || h->handed) return;
    unlist(h);
    if (h->goaway || h->draining || h->next_id >= 0x7ffffff0) {
        die(h, FETCH_CLOSED, "the connection closed", H2_NO_ERROR);
        unref(h);
        return;
    }
    h->idle = true;
    sl_fetch_idle_put(h->base, c);
}

static bool same_place(const FetchConn *base, const FetchCall *c, int64_t config) {
    return base->port == c->parsed.port && base->tls_config == config && strcmp(base->host, c->parsed.host) == 0;
}

/* Streamed bodies that nobody's read for as long as their requests had, which would otherwise keep their streams forever. */
static void expire_unread(H2Conn *h) {
    const uint64_t now = sl_now_ns();
    for (H2Stream *s = h->streams, *after; s; s = after) {
        after = s->next;
        if (s->call->streaming && s->headed && !s->call->waiter.parked && h->reader != &s->call->waiter && now >= s->call->finish_by) {
            sl_fetch_say(s->call, FETCH_TIMEOUT_REQUEST, "");
            reset_stream(s, H2_CANCEL);
        }
    }
}

/*
 * Whether `c` can have a stream on `h` now: a place free past the limit's, past those kept for someone woken to take them, and past one for each who has
 * waited longer than `c` for this place on any of its connections, which `hand_out` gives them first. One that's never waited came after all of them. A
 * stream kept for `c` and taken back by a lower limit, or a request sent again, waits behind only those who came before it.
 */
static bool room_for(H2Conn *h, const FetchCall *c) {
    if (!takes_streams(h)) return false;
    int ahead = 0;
    for (const H2Conn *o = busy.first; o; o = o->next) {
        if (!o->queue || !same_conn_place(o, h)) continue;
        for (const FetchCall *w = o->queue; w && (!c->ticket || w->ticket < c->ticket); w = w->next_waiting) ahead++;
    }
    const bool room = h->live + h->handed + ahead < stream_limit(h);
    if (ahead > 0) {
        /* With a place left for `c`, which isn't taken until it opens its stream. Without one, every free place goes to those ahead. */
        if (room) h->handed++;
        hand_out(h);
        if (room) h->handed--;
    }
    return room;
}

static FetchConn *h2_find(FetchCall *c, int64_t config) {
    after_fork();
    /* Woken with a stream kept for it, which it takes if the connection still takes streams and the server's limit hasn't come down meanwhile, past what
     * those ahead of it need. If it has, it waits again where its ticket puts it. The wait's reference on the connection is let go of either way. */
    if (c->handed) {
        H2Conn *h = c->queued_on;
        c->handed = false;
        c->queued_on = NULL;
        h->handed--;
        if (room_for(h, c)) {
            FetchConn *base = h->base;
            unref(h);
            return base;
        }
        /* A kept place was one that comes free, and without it there may be none, so what's waiting is looked at again. */
        hand_out(h);
        settle(h, c);
        unref(h);
    }
    for (H2Conn *h = busy.first, *next; h; h = next) {
        next = h->next;
        if (!same_place(h->base, c, config)) continue;
        h->refs++;
        expire_unread(h);
        if (!h->reader) catch_up(h);
        if (!h->flusher && !h->dead && h->out_len > h->out_pos) (void)write_out(h);
        const bool room = room_for(h, c);
        if (!room) settle(h, c);
        FetchConn *base = h->base;
        const bool gone = h->refs == 1;
        unref(h);
        if (room && !gone) return base;
    }
    return NULL;
}

/* How much of the time allowed to connect can go on waiting for another task's connection, and how many such waits can end with no connection made. A stuck
 * handshake is given up on while there's still time to make another; whoever gives up first makes it, and the rest wait on that one. */
#define DIAL_WAIT_PART 4
#define DIAL_WAITS 2

/* The soonest a streamed body on `h` that nobody reads runs out of time, if that's before `until`. */
static uint64_t unread_until(const H2Conn *h, uint64_t now, uint64_t until) {
    for (const H2Stream *s = h->streams; s; s = s->next) {
        if (s->call->streaming && s->headed && s->call->finish_by > now && s->call->finish_by < until) until = s->call->finish_by;
    }
    return until;
}

/* A connection to the same place as `h`, and not `also`, that a place can come free on with nobody to hear it. */
static H2Conn *unheard_besides(const H2Conn *h, const H2Conn *also) {
    for (H2Conn *o = busy.first; o; o = o->next) {
        if (o != h && o != also && unheard(o) && same_conn_place(o, h)) return o;
    }
    return NULL;
}

static H2Conn *unheard_beside(const H2Conn *h) { return unheard_besides(h, NULL); }

/* How long one waiting for a stream goes between looks at the connections to its place that nobody reads, when there are more of them than the one it
 * reads. */
#define LOOK_AROUND (100 * 1000000ull)

/* What's been said on each connection to `h`'s place that nobody reads, other than `reads`, without waiting for more, and a streamed body there that nobody
 * reads given up once its time is up, as `h2_find` does. */
static void look_around(H2Conn *h, const H2Conn *reads, const FetchCall *c) {
    for (H2Conn *o = busy.first, *next; o; o = next) {
        next = o->next;
        if (o == h || o == reads || !unheard(o) || !same_conn_place(o, h)) continue;
        o->refs++;
        expire_unread(o);
        catch_up(o);
        if (!o->flusher && !o->dead && o->out_len > o->out_pos) (void)write_out(o);
        settle(o, c);
        unref(o);
    }
}

/* Done reading `o`, another connection than the one `c` waits on: whoever's waiting can read it now, and with nothing left on it, it's put away. */
static void leave_beside(H2Conn *o, const FetchCall *c) {
    if (!o->reader) pass_reading(o);
    settle(o, c);
    unref(o);
}

/*
 * Waits in line for a stream on `h`, which has as many going as it allows, or others waiting already. It ends with a stream kept for this, which `h2_find`
 * takes, with the connection no use any more, so that this looks elsewhere, as it was never sent, or with this out of time or cancelled. Whoever finds nobody
 * reading the connection does it meanwhile, as a stream can end, the connection close, or a GOAWAY or SETTINGS come with nobody else to hear it. A streamed
 * body nobody reads holds its stream until its request's time is up, and this looks then, as `h2_find` would.
 *
 * A place can come free on another connection to the same place too, which `hand_out` keeps for whoever has waited longest, wherever that waits. Nobody
 * reads a connection whose streams' tasks aren't waiting on them, such as one with only event streams that nobody's reading, so if this connection has a
 * reader already, this reads such a one instead, while it waits. A task reads one socket at a time, so it's one each: with more connections nobody reads
 * than are waiting, each waiting one reads one, and looks at the others once `LOOK_AROUND` has gone by since it last did, whatever arrives on the one it
 * reads meanwhile. So a place there is heard within about `LOOK_AROUND` of coming free, as long as this thread gets to run it, and a body there that
 * nobody reads gives up its stream within about that of its time being up. Whoever leaves the line offers what nobody reads to whoever's still in it, as
 * it may have been woken to read that and be leaving before it did.
 */
static bool wait_for_stream(FetchCall *c, H2Conn *h) {
    h->refs++;
    c->queued_on = h;
    c->handed = false;
    c->next_waiting = NULL;
    c->task = sl_current_task();
    /* In the order of their tickets, which is the order they first came in: at the end, unless this waited or had a stream before, and the server's limit
     * took back the one kept for it, or turned it away unseen, which goes back where it was. */
    if (!c->ticket) c->ticket = ++busy.tickets;
    if (!h->queue_last || h->queue_last->ticket < c->ticket) {
        if (h->queue_last) {
            h->queue_last->next_waiting = c;
        } else {
            h->queue = c;
        }
        h->queue_last = c;
    } else {
        FetchCall **at = &h->queue;
        while ((*at)->ticket < c->ticket) at = &(*at)->next_waiting;
        c->next_waiting = *at;
        *at = c;
    }
    busy.waiting++;
    /* The other connection this is reading, which it holds a reference to until it stops. */
    H2Conn *beside = NULL;
    Moved moved = MOVED_DATA;
    /* When it next looks at the connections it doesn't read, or 0 while there are none. Kept from one turn to the next, as whatever arrives on the one it
     * reads ends a turn, and would otherwise put the look off for as long as it went on arriving. */
    uint64_t look_at = 0;
    while (moved == MOVED_DATA && c->queued_on == h && !c->handed) {
        /* Reading a dead connection returns at once, so this leaves it, whether or not anything has said to. */
        if (h->dead) {
            unqueue(h, c);
            c->queued_on = NULL;
            break;
        }
        H2Conn *reads = h->reader ? unheard_beside(h) : h;
        if (beside && reads != beside) {
            leave_beside(beside, c);
            beside = NULL;
        }
        if (reads && reads != h && !beside) {
            beside = reads;
            beside->refs++;
        }
        const uint64_t now = sl_now_ns();
        uint64_t until = unread_until(h, now, c->finish_by);
        if (beside) until = unread_until(beside, now, until);
        /* More connections nobody reads than this can: it reads one, and looks at the rest every so often. */
        if (!reads || !unheard_besides(h, reads)) {
            look_at = 0;
        } else {
            if (!look_at) look_at = now + LOOK_AROUND;
            if (now >= look_at) {
                look_around(h, reads, c);
                look_at = now + LOOK_AROUND;
                if (c->handed || c->queued_on != h) continue;
            }
            if (until > look_at) until = look_at;
        }
        c->waiter.changed = false;
        if (reads) {
            reads->reader = &c->waiter;
            c->reads = reads;
            moved = pump(reads, until, true);
            c->reads = NULL;
            reads->reader = NULL;
        } else {
            moved = park(&c->waiter, until);
        }
        if (moved == MOVED_TIMEOUT && sl_now_ns() < c->finish_by) {
            H2Conn *both[2] = {h, beside};
            for (int i = 0; i < 2 && both[i]; i++) {
                expire_unread(both[i]);
                if (!both[i]->flusher && !both[i]->dead && both[i]->out_len > both[i]->out_pos) (void)write_out(both[i]);
            }
            moved = MOVED_DATA;
        }
    }
    busy.waiting--;
    if (beside) leave_beside(beside, c);
    if (!h->reader) pass_reading(h);
    /* This may have been woken to read a connection nobody reads, and be leaving before it did: whoever's still waiting is offered it. */
    if (busy.waiting) {
        H2Conn *left = unheard_beside(h);
        if (left) pass_reading(left);
    }
    if (moved == MOVED_DATA) {
        /* A stream kept for it here keeps this reference too, for `h2_find`; one kept on another connection has a reference of its own. Sent elsewhere, or
         * kept elsewhere, it can be the last on this connection, which then has to be put away. */
        if (!c->handed || c->queued_on != h) {
            settle(h, c);
            unref(h);
        }
        return true;
    }
    H2Conn *on = c->queued_on;
    if (on) {
        if (c->handed) {
            c->handed = false;
            on->handed--;
            hand_out(on);
            if (on != h) {
                settle(on, c);
                unref(on);
            }
        } else {
            unqueue(on, c);
        }
        c->queued_on = NULL;
    }
    if (moved == MOVED_TIMEOUT) sl_fetch_say(c, FETCH_TIMEOUT_REQUEST, "");
    settle(h, c);
    unref(h);
    return false;
}

static bool h2_wait_for_dial(FetchCall *c, int64_t config) {
    after_fork();
    /* `h2_find` found no room on any, so it waits on one worth waiting on, rather than making another connection that would have the same limit. */
    for (H2Conn *h = busy.first; h; h = h->next) {
        if (same_place(h->base, c, config) && worth_waiting(h, sl_current_task())) return wait_for_stream(c, h);
    }
    if (c->dial_waits >= DIAL_WAITS) return false;
    for (Dial *d = busy.dials; d; d = d->next) {
        if (d->serial <= c->dial_seen || d->port != c->parsed.port || d->config != config || strcmp(d->host, c->parsed.host) != 0) continue;
        c->dial_waits++;
        c->dial_seen = d->serial;
        c->dial = d;
        c->next_waiting = NULL;
        *d->waiters_end = c;
        d->waiters_end = &c->next_waiting;
        uint64_t until = sl_deadline_ms(c->connect_ms / DIAL_WAIT_PART);
        if (c->connect_by < until) until = c->connect_by;
        (void)park(&c->waiter, until);
        /* Whoever was connecting takes everyone off as it finishes, so still being on it means this gave up first. */
        if (c->dial) {
            for (FetchCall **at = &d->waiters; *at; at = &(*at)->next_waiting) {
                if (*at != c) continue;
                *at = c->next_waiting;
                if (!*at) d->waiters_end = at;
                break;
            }
            c->dial = NULL;
        }
        return !sl_unwinding;
    }
    return false;
}

static void h2_dialing(FetchCall *c, int64_t config, bool begun) {
    after_fork();
    if (begun) {
        Dial *d = calloc(1, sizeof *d);
        if (!d) abort();
        snprintf(d->host, sizeof d->host, "%s", c->parsed.host);
        d->port = c->parsed.port;
        d->config = config;
        d->serial = ++busy.dial_serial;
        d->waiters_end = &d->waiters;
        d->next = busy.dials;
        busy.dials = d;
        c->dial = d;
        return;
    }
    Dial *d = c->dial;
    c->dial = NULL;
    if (!d) return;
    for (Dial **at = &busy.dials; *at; at = &(*at)->next) {
        if (*at != d) continue;
        *at = d->next;
        break;
    }
    for (FetchCall *waiter = d->waiters, *next; waiter; waiter = next) {
        next = waiter->next_waiting;
        /* A wait that ended with a connection made counts for nothing: those in a burst that each GOAWAY or open-ended stream sends elsewhere wait for one
         * connection every time. Only waits on handshakes that stuck or failed are counted, so that those can't hold it back for long. */
        if (d->made) waiter->dial_waits--;
        waiter->dial = NULL;
        waiter->next_waiting = NULL;
        wake(&waiter->waiter);
    }
    free(d);
}

static bool h2_start(FetchCall *c, FetchConn *base) {
    H2Conn *h = calloc(1, sizeof *h);
    char *buf = h ? realloc(base->buf, READ_BUFFER) : NULL;
    if (!buf) abort();
    base->buf = buf;
    base->cap = READ_BUFFER;
    base->h2 = h;
    h->base = base;
    h->refs = 1;
    h->next_id = 1;
    sl_h2_settings_default(&h->peer);
    h->send_window = H2_DEFAULT_WINDOW;
    h->recv_window = CONN_WINDOW;
    h->max_head = c->max_head;
    h->ack_by = sl_deadline_ms(c->connect_ms);
    /* A request asked again, after the server turned it away, can still have what the end of its last stream said: that's nothing to do with this one. */
    c->waiter.changed = c->sender.changed = false;
    h->heard_at = sl_now_ns();
    sl_hpack_decoder_init(&h->decoder, TABLE_SIZE);
    sl_hpack_encoder_init(&h->encoder, TABLE_SIZE);

    memcpy(out_room(h, H2_PREFACE_LEN), H2_PREFACE, H2_PREFACE_LEN);
    h->out_len += H2_PREFACE_LEN;
    h->out_added += H2_PREFACE_LEN;
    uint8_t settings[18];
    size_t n = sl_h2_write_setting(settings, H2_SET_ENABLE_PUSH, 0);
    n += sl_h2_write_setting(settings + n, H2_SET_WINDOW, STREAM_WINDOW);
    n += sl_h2_write_setting(settings + n, H2_SET_HEADER_LIST, (uint32_t)(c->max_head > 0x7fffffff ? 0x7fffffff : c->max_head));
    queue_frame(h, H2_SETTINGS, 0, 0, settings, n);
    queue_u32(h, H2_WINDOW_UPDATE, 0, CONN_WINDOW - H2_DEFAULT_WINDOW);

    /* The server's SETTINGS come first, and say how many streams it'll have, so nothing's asked until they're in. It's all part of connecting. */
    Moved moved = flush_wait(h, &c->waiter, NULL, h->out_added, c->connect_by);
    h->reader = &c->waiter;
    while (moved == MOVED_DATA && !h->dead && !h->peer_seen) moved = pump(h, c->connect_by, true);
    h->reader = NULL;
    if (h->dead) {
        c->kind = h->dead_kind;
        snprintf(c->why, sizeof c->why, "%s", h->dead_kind == FETCH_CLOSED ? "the connection closed before HTTP/2 had begun" : h->dead_why);
    } else if (moved == MOVED_TIMEOUT) {
        sl_fetch_say(c, FETCH_TIMEOUT_CONNECT, "");
    }
    if (!h->dead && moved == MOVED_DATA && stream_limit(h) == 0) {
        /* Sending one anyway would only be to have it turned away. */
        sl_fetch_say(c, FETCH_CLOSED, "the server takes no requests on this connection: it allows no streams at all");
        die(h, FETCH_CLOSED, "the connection closed", H2_NO_ERROR);
    }
    if (h->dead || moved != MOVED_DATA) {
        h->dead = true;
        unref(h);
        return false;
    }
    list_busy(h);
    /* For those waiting for whoever is making it. */
    if (c->dial) ((Dial *)c->dial)->made = true;
    return true;
}

static bool is_secret(const char *name, size_t len) {
    static const char *const WHOLE[] = {"authorization", "proxy-authorization", "cookie", "set-cookie"};
    static const char *const PART[] = {"token", "secret", "api-key", "apikey"};
    for (size_t i = 0; i < sizeof WHOLE / sizeof *WHOLE; i++) {
        if (strlen(WHOLE[i]) == len && memcmp(name, WHOLE[i], len) == 0) return true;
    }
    for (size_t i = 0; i < sizeof PART / sizeof *PART; i++) {
        if (memmem(name, len, PART[i], strlen(PART[i]))) return true;
    }
    return false;
}

/* Values that differ each time would only push the ones that don't out of the table. */
static bool changes_each_time(const char *name, size_t len) {
    static const char *const NAMES[] = {"content-length", "traceparent", "tracestate", "if-none-match", "if-modified-since", "if-match", "range", "date"};
    for (size_t i = 0; i < sizeof NAMES / sizeof *NAMES; i++) {
        if (strlen(NAMES[i]) == len && memcmp(name, NAMES[i], len) == 0) return true;
    }
    return false;
}

/* The request's head, as HEADERS and as many CONTINUATION frames as it takes at 16 KiB each, which every server has to accept. It's all added at once, with no park, so streams start in the order of
 * their numbers and header blocks reach the server's table in the order they left this one. `length` is how long the body will be, or under zero for one that
 * says nothing of its length and ends when its stream does. */
static void send_head(H2Conn *h, H2Stream *s, int64_t length) {
    FetchCall *c = s->call;
    const FetchUrl *u = &c->parsed;
    /* A field takes at most eleven bytes more than its name and value, and a line has four of those already. */
    const size_t room = c->method_len + u->authority_len + u->target_len + c->lines_len * 4 + 1024;
    uint8_t *block = malloc(room);
    char *lower = malloc(c->lines_len + u->target_len + 2);
    if (!block || !lower) abort();
    size_t n = sl_hpack_encode(&h->encoder, block, ":method", 7, c->method, c->method_len, HPACK_INDEXED);
    n += sl_hpack_encode(&h->encoder, block + n, ":scheme", 7, h->base->tls ? "https" : "http", h->base->tls ? 5 : 4, HPACK_INDEXED);

    /* A `Host` of the caller's is where the request says it's for, as it is over HTTP/1.1. */
    const char *authority = c->url + u->authority_at;
    size_t authority_len = u->authority_len;
    const char *at = c->lines, *end = at + c->lines_len;
    while (at < end) {
        const char *line_end = memchr(at, '\r', (size_t)(end - at));
        const char *colon = memchr(at, ':', (size_t)(line_end - at));
        if (colon - at == 4 && strncasecmp(at, "host", 4) == 0) {
            authority = colon + 2;
            authority_len = (size_t)(line_end - authority);
        }
        at = line_end + 2;
    }
    n += sl_hpack_encode(&h->encoder, block + n, ":authority", 10, authority, authority_len, HPACK_INDEXED);
    size_t path_len = 0;
    if (u->target_needs_slash) lower[path_len++] = '/';
    memcpy(lower + path_len, c->url + u->target_at, u->target_len);
    path_len += u->target_len;
    n += sl_hpack_encode(&h->encoder, block + n, ":path", 5, lower, path_len, HPACK_PLAIN);

    at = c->lines;
    while (at < end) {
        const char *line_end = memchr(at, '\r', (size_t)(end - at));
        const char *colon = memchr(at, ':', (size_t)(line_end - at));
        const size_t name_len = (size_t)(colon - at);
        for (size_t i = 0; i < name_len; i++) lower[i] = at[i] >= 'A' && at[i] <= 'Z' ? (char)(at[i] + 32) : at[i];
        /* Without the space or tab at either end that HTTP/1.1 tolerates and that makes a field malformed here. */
        const char *value = colon + 2;
        size_t value_len = (size_t)(line_end - value);
        while (value_len > 0 && (value[0] == ' ' || value[0] == '\t')) value++, value_len--;
        while (value_len > 0 && (value[value_len - 1] == ' ' || value[value_len - 1] == '\t')) value_len--;
        if (!(name_len == 4 && memcmp(lower, "host", 4) == 0)) {
            const HpackHow how = is_secret(lower, name_len) ? HPACK_NEVER : changes_each_time(lower, name_len) ? HPACK_PLAIN : HPACK_INDEXED;
            n += sl_hpack_encode(&h->encoder, block + n, lower, name_len, value, value_len, how);
        }
        at = line_end + 2;
    }
    if (length > 0 || (length == 0 && c->wants_length)) {
        char digits[24];
        const int len = snprintf(digits, sizeof digits, "%lld", (long long)length);
        n += sl_hpack_encode(&h->encoder, block + n, "content-length", 14, digits, (size_t)len, HPACK_PLAIN);
    }
    free(lower);

    const size_t frame = H2_DEFAULT_FRAME;
    size_t sent = 0;
    do {
        const size_t piece = n - sent < frame ? n - sent : frame;
        const bool last = sent + piece == n;
        const uint8_t flags = (uint8_t)((last ? H2_END_HEADERS : 0) | (sent == 0 && length == 0 ? H2_END_STREAM : 0));
        queue_frame(h, sent == 0 ? H2_HEADERS : H2_CONTINUATION, flags, s->id, block + sent, piece);
        sent += piece;
    } while (sent < n);
    free(block);
    if (length == 0) s->sent_end = true;
}

static void drop_stream(FetchCall *c) {
    H2Stream *s = c->stream;
    c->stream = NULL;
    free(s->queue);
    free(s);
}

/* Starts a request: its stream, and its head. Nothing here parks, so the stream's number and its header block go out in the order they were made. */
static void h2_open(FetchCall *c, FetchConn *base, int64_t length) {
    H2Conn *h = base->h2;
    const bool was_idle = !h->listed;
    if (was_idle) {
        /* From the idle list, which has let go of it, and that reference is the busy list's now. */
        list_busy(h);
    }
    H2Stream *s = calloc(1, sizeof *s);
    if (!s) abort();
    s->call = c;
    s->conn = h;
    s->id = h->next_id;
    h->next_id += 2;
    s->send_window = h->peer.window;
    s->recv_window = STREAM_WINDOW;
    s->opened = sl_now_ns();
    s->next = h->streams;
    h->streams = s;
    h->live++;
    h->refs++;
    c->stream = s;
    c->waiter.changed = c->sender.changed = false;
    c->since_look = 0;
    /* Its place in line stays, or begins now if it never waited, so that if it's turned away unseen and sent again, it waits where it was. */
    if (c->ticket == 0) c->ticket = ++busy.tickets;
    c->task = sl_current_task();
    send_head(h, s, length);
    /* A new connection's other places, or one back from the idle list, for those waiting on the place's other connections. */
    if (s->id == 1 || was_idle) hand_out(h);
    /* A body made a piece at a time goes back to the program that makes it, which doesn't read the connection meanwhile: if nobody does, it's offered to
     * whoever's waiting, as a place can come free on it. */
    if (c->pushing && busy.waiting && !h->reader) pass_reading(h);
}

/*
 * Whether another stream on the connection has been waiting for room longer than `s`, and has been woken to look at some but hasn't yet run. If so, `s` lets
 * it go first.
 *
 * When the connection's window is what holds several bodies back, a WINDOW_UPDATE wakes every stream that's waiting for it, and the first to run takes the
 * room. Without this, that's the task that was reading the connection, which carries on without parking, or one that was already queued to run, and then
 * the newest stream, as `on_window` wakes them in the order of `h->streams`. So a few streams took every bit of room while the rest waited until those had
 * finished: with twelve bodies at once, the first ended after a fifth of all of them had gone. Now a stream that finds room yields while one that began
 * waiting before it has been woken: the woken ones run, the one that's waited longest takes first, and then this one takes what's left, if anything. One
 * that took room and waits again counts from then, so the room goes round.
 *
 * Only a stream that's in `await` for room, and has been woken there, is let go first. Such a stream is queued to run, as the one reading the connection
 * returns from `await` as soon as it's been woken, so yielding lets it run, and once it has it isn't `changed`. One that's waiting for anything else, or for
 * its own stream's window, holds nobody up. So the yields end once the woken have run, unless the server keeps waking them, and MAX_DEFERS bounds them
 * all the same.
 */
#define MAX_DEFERS 16
static bool waited_longer(const H2Conn *h, const H2Stream *s) {
    for (const H2Stream *w = h->streams; w; w = w->next) {
        if (w != s && w->wants_window && w->call->sender.changed && !w->done && w->waiting_since && (!s->waiting_since || w->waiting_since < s->waiting_since)) return true;
    }
    return false;
}

/*
 * One run of a request's body, as DATA frames, and with `ends` the last of it. The run is in memory already: a file's is read before this is called, and a
 * piece the program made is the program's. So nothing between looking at the windows and taking from them can park, and that's what keeps several bodies on one
 * connection inside what the server allowed. If the bytes were fetched after the room was worked out, as a file's once were, a task parked on its read would
 * leave the room it had counted on to be counted on again by another.
 *
 * Every park in here comes before the windows are next read, and none between reading them and taking from them: waiting for what's been added to go out
 * to the socket, waiting for a WINDOW_UPDATE, and giving other tasks a turn.
 */
static Moved h2_data(FetchCall *c, const char *from, size_t len, bool ends) {
    H2Stream *s = c->stream;
    H2Conn *h = s->conn;
    size_t sent = 0;
    Moved moved = MOVED_DATA;
    bool looked = false;
    int deferred = 0;
    /* A body whose length nobody said ends with a frame of nothing, which takes no room in any window. */
    if (len == 0 && ends && !s->done && !s->sent_end) {
        queue_frame(h, H2_DATA, H2_END_STREAM, s->id, NULL, 0);
        s->sent_end = true;
    }
    /* A server that answers before it has all of a body ends the stream when its answer is complete, and `end_stream` then resets it, so `s->done` is what stops
     * the rest from going. A head alone doesn't: the server may be answering as it reads. */
    while (sent < len && !s->done && moved == MOVED_DATA) {
        /* What the server has said is looked at as a body goes: a file's run apart, and before each piece the program made. A body that never has to wait,
         * for room in a window or in the socket, would otherwise never hear that its stream had ended, and all of it would go to a server that had answered
         * already, or reset it. That's so even when another task is reading the connection, as it can't run while this doesn't wait: a body going alongside
         * its answer is read by a task that's waiting on the socket while this one sends, and a few thousand small pieces to a stream that has ended are a
         * flood that a server ends the connection over. Another task that's reading is parked between frames, so this can read meanwhile, and `notify` wakes
         * it if this read something for it. This reads what has arrived and waits for nothing, so it's no park. */
        if (c->since_look >= FETCH_FILE_PIECE || (c->pushing && !looked)) {
            looked = true;
            c->since_look = 0;
            catch_up(h);
            continue;
        }
        int64_t room = h->send_window < s->send_window ? h->send_window : s->send_window;
        /* Not a few bytes at a time as a few bytes of window come back, which with several bodies going up at once turns into thousands of tiny frames, each answered
         * with a few bytes more: a frame's worth, or half of what the server starts a stream with if that's less, or all that's left of this run. */
        int64_t worth = h->peer.window / 2 < H2_DEFAULT_FRAME ? h->peer.window / 2 : H2_DEFAULT_FRAME;
        if (worth < 1) worth = 1;
        if ((size_t)worth > len - sent) worth = (int64_t)(len - sent);
        if (room < worth) {
            if (!s->waiting_since) s->waiting_since = ++h->waits;
            /* What's been added has to be out before there's any point waiting to be told there's room for more. */
            moved = flush_wait(h, &c->sender, s, h->out_added, c->finish_by);
            if (moved != MOVED_DATA || s->done) break;
            if ((h->send_window < s->send_window ? h->send_window : s->send_window) >= worth) continue;
            s->wants_window = true;
            moved = await(h, s, &c->sender, c->finish_by);
            s->wants_window = false;
            continue;
        }
        /* Room that a stream which has waited longer was woken for goes to that one first: see `waited_longer`. This parks, so the room is read again. */
        if (deferred < MAX_DEFERS && waited_longer(h, s)) {
            deferred++;
            sl_yield();
            if (sl_unwinding) moved = MOVED_CANCELLED;
            continue;
        }
        deferred = 0;
        s->waiting_since = 0;
        /* A frame of the smallest size there can be, whatever more the server would take, so that what's waiting to be written stays small. */
        if (room > H2_DEFAULT_FRAME) room = H2_DEFAULT_FRAME;
        if ((size_t)room > len - sent) room = (int64_t)(len - sent);
        /* From `room` being read above to here there's no park, so no other task has run, and the room is still there to take. */
        h->send_window -= room;
        s->send_window -= room;
        const bool last = ends && sent + (size_t)room == len;
        queue_frame(h, H2_DATA, last ? H2_END_STREAM : 0, s->id, from + sent, (size_t)room);
        h->owed += room;
        s->owed += room;
        sent += (size_t)room;
        c->since_look += (size_t)room;
        if (last) s->sent_end = true;
        if (h->out_len - h->out_pos > OUT_HIGH) moved = flush_wait(h, &c->sender, s, h->out_added, c->finish_by);
        /* A socket that takes everything never makes this wait, and other tasks are owed a turn all the same, as they are while a body goes up over HTTP/1.1. */
        c->burst += (size_t)room;
        if (moved == MOVED_DATA && c->burst >= BURST_BYTES) {
            c->burst = 0;
            sl_yield();
            if (sl_unwinding) moved = MOVED_CANCELLED;
        }
    }
    /* However it ended, this stream isn't waiting for room now, so nobody lets it go first. */
    s->waiting_since = 0;
    /* A piece the program made is seen out to the socket before the next is asked for, however small it is. Whatever makes them can be slow, and the
     * server shouldn't be kept waiting for a buffer here to fill with what was made long ago. */
    if (c->pushing && moved == MOVED_DATA && !s->done) moved = flush_wait(h, &c->sender, s, h->out_added, c->finish_by);
    /* The stream ending under a body isn't a failure of the sending: `h2_close` says what it was. */
    if (moved == MOVED_DATA && s->done && sent < len) return MOVED_EOF;
    return moved;
}

/* The rest of a request, once its body has gone or stopped going: what's waiting is seen out, the response is waited for, and a stream that's still open after
 * anything went wrong is reset, so the server stops too and the connection carries on for everyone else. */
static Exchanged h2_close(FetchCall *c, Moved moved) {
    H2Stream *s = c->stream;
    H2Conn *h = s->conn;
    if (moved == MOVED_EOF) moved = MOVED_DATA;
    if (moved == MOVED_DATA && !s->done) moved = flush_wait(h, &c->waiter, s, h->out_added, c->finish_by);
    while (moved == MOVED_DATA && !s->done && !(c->streaming && s->headed)) moved = await(h, s, &c->waiter, c->finish_by);

    if (!s->done && moved == MOVED_TIMEOUT) {
        sl_fetch_say(c, FETCH_TIMEOUT_REQUEST, "");
        /* A connection that said nothing at all for as long as this waited isn't one to give anyone else. */
        if (h->heard_at < s->opened) h->draining = true;
    }
    if (!s->done && moved != MOVED_DATA) {
        reset_stream(s, H2_CANCEL);
        if (!h->flusher && !h->dead) (void)write_out(h);
    }

    Exchanged result = EXCHANGE_FAILED;
    if (!s->done || s->done == DONE_OK) {
        result = c->streaming ? EXCHANGE_STREAMING : EXCHANGED;
    } else if (s->done == DONE_AGAIN || s->done == DONE_STALE || s->done == DONE_HTTP1) {
        result = s->done == DONE_AGAIN ? EXCHANGE_AGAIN : s->done == DONE_STALE ? EXCHANGE_STALE : EXCHANGE_HTTP1;
        /* As if it had never been asked. */
        sl_release(c->head_text);
        c->head_text = NULL;
        c->head = (FetchHead){0};
        c->body_len = 0;
        c->trailers_len = 0;
        c->streamed = 0;
        c->responded = false;
        c->was_h2 = false;
    }
    if (result != EXCHANGE_STREAMING) {
        drop_stream(c);
        settle(h, c);
        unref(h);
    }
    return result;
}

/* The sending task's end of a body going alongside its answer: the end of the body seen out to the socket, or, if sending failed or stopped, the stream reset,
 * so the server stops too. The answer is the reading task's to wait for, and the stream is kept for it. */
static void h2_sent(FetchCall *c, Moved moved) {
    H2Stream *s = c->stream;
    H2Conn *h = s->conn;
    if (moved == MOVED_EOF) moved = MOVED_DATA;
    if (moved == MOVED_DATA && !s->done) moved = flush_wait(h, &c->sender, s, h->out_added, c->finish_by);
    if (s->done || moved == MOVED_DATA) return;
    /* The reading task has to hear that the body stopped, or the end of its stream would look like the end of the answer. */
    if (!c->kind) sl_fetch_say(c, moved == MOVED_TIMEOUT ? FETCH_TIMEOUT_REQUEST : FETCH_BAD_REQUEST, moved == MOVED_TIMEOUT ? "" : "its body was stopped before it ended");
    reset_stream(s, H2_CANCEL);
    if (!h->flusher && !h->dead) (void)write_out(h);
}

/* The reading task's: until the answer's head is in, the stream has ended, or something has failed, which resets the stream. It's kept either way, for
 * `next`, and for the request to let go of. A head that's in is EXCHANGE_STREAMING, even if all of the answer is in too. */
static Exchanged h2_answer(FetchCall *c) {
    H2Stream *s = c->stream;
    H2Conn *h = s->conn;
    Moved moved = MOVED_DATA;
    while (moved == MOVED_DATA && !s->done && !s->headed && !c->kind) moved = await(h, s, &c->waiter, c->finish_by);
    if (!s->done && !s->headed && moved == MOVED_TIMEOUT) {
        sl_fetch_say(c, FETCH_TIMEOUT_REQUEST, "");
        if (h->heard_at < s->opened) h->draining = true;
    }
    if (!s->done && (c->kind || (!s->headed && moved != MOVED_DATA))) {
        reset_stream(s, H2_CANCEL);
        if (!h->flusher && !h->dead) (void)write_out(h);
    }
    if (c->kind) return EXCHANGE_FAILED;
    if (s->headed) return EXCHANGE_STREAMING;
    return s->done == DONE_AGAIN ? EXCHANGE_AGAIN : s->done == DONE_STALE ? EXCHANGE_STALE : s->done == DONE_HTTP1 ? EXCHANGE_HTTP1 : EXCHANGE_FAILED;
}

/* The answer's side has let go while the body's still going: the stream is reset, and kept for the sending task to finish with. */
static void h2_stop(FetchCall *c) {
    H2Stream *s = c->stream;
    H2Conn *h = s->conn;
    if (s->done) return;
    if (h->dead) {
        finish(s, DONE_FAILED);
        return;
    }
    reset_stream(s, H2_CANCEL);
    if (!h->flusher) (void)write_out(h);
}

/* The next piece of a streamed body, as fetch.c's `sl_fetch_next` gives one: "" at its end, or on a failure that `kind` says. */
static SlString *h2_next(FetchCall *c) {
    H2Stream *s = c->stream;
    H2Conn *h = s->conn;
    for (;;) {
        if (c->kind) return sl_fetch_empty();
        if (s->queue_pos < s->queue_len) {
            const size_t taken = s->queue_len - s->queue_pos;
            SlString *piece = sl_string_copy(s->queue + s->queue_pos, (int64_t)taken);
            s->queue_pos = s->queue_len = 0;
            if (!s->done) {
                give_back(h, s, (int64_t)taken);
                if (!h->flusher && !h->dead && h->out_len > h->out_pos) (void)write_out(h);
            }
            return piece;
        }
        if (s->done) {
            settle(h, c);
            return sl_fetch_empty();
        }
        const Moved moved = await(h, s, &c->waiter, c->finish_by);
        if (moved == MOVED_DATA) continue;
        if (!s->done) {
            if (moved == MOVED_TIMEOUT) sl_fetch_say(c, FETCH_TIMEOUT_REQUEST, "");
            reset_stream(s, H2_CANCEL);
            if (!h->flusher && !h->dead) (void)write_out(h);
            settle(h, c);
            return sl_fetch_empty();
        }
    }
}

/* The request is being released, which for one still going is a cancel: its stream is reset, written without waiting as this task may be unwinding, and the
 * connection carries on for everyone else. */
static void h2_abandon(FetchCall *c) {
    H2Stream *s = c->stream;
    H2Conn *h = s->conn;
    if (!s->done && !h->dead) {
        reset_stream(s, H2_CANCEL);
        if (!h->flusher) (void)write_out(h);
    } else if (!s->done) {
        finish(s, DONE_FAILED);
    }
    drop_stream(c);
    settle(h, c);
    unref(h);
}

static bool h2_usable(FetchConn *base) {
    H2Conn *h = base->h2;
    h->refs++;
    if (!h->dead) catch_up(h);
    if (!h->dead && h->out_len > h->out_pos) (void)write_out(h);
    /* What it said while it was kept can have been that it'll have no more streams, or none for now. */
    const bool usable = !h->dead && !h->goaway && !h->draining && h->live < stream_limit(h);
    unref(h);
    return usable;
}

static void h2_release(FetchConn *base, bool goodbye) {
    H2Conn *h = base->h2;
    h->idle = false;
    if (!goodbye) {
        h->forked = true;
        h->dead = true;
    } else if (!h->dead) {
        /* Its last stream, which is none, so a server knows nothing's on its way. */
        uint8_t payload[8] = {0};
        queue_frame(h, H2_GOAWAY, 0, 0, payload, sizeof payload);
        (void)write_out(h);
        if (!h->dead) die(h, FETCH_CLOSED, "the connection closed", H2_NO_ERROR);
    }
    unref(h);
}

/* Not for a connection that's only for one request, which has nothing to share, unless it was asked for by prior knowledge. */
static bool h2_wanted(const FetchCall *c, int64_t config) { return !c->http1_only && (config ? c->max_idle > 0 : c->h2_plain) && h2_knows(c, config) != FETCH_PLACE_HTTP1_REQUIRED; }

static bool h2_chosen(FetchConn *conn) { return !conn->tls || sl_fetch_tls_ops->spoke_h2(conn->tls); }

static const FetchH2Ops OPS = {h2_wanted, h2_chosen, h2_find, h2_wait_for_dial, h2_dialing, h2_knows, h2_learned, h2_start, h2_open, h2_data, h2_close, h2_next, h2_abandon, h2_usable, h2_release};

const FetchH2Alongside sl_fetch_h2_alongside = {h2_sent, h2_answer, h2_stop};

void sl_fetch_h2_unlimited(FetchCall *c) {
    const H2Stream *s = c->stream;
    if (!s->done) hand_out(s->conn);
}

static void h2_can_be_used(void) { sl_fetch_h2_ops = &OPS; }

void sl_fetch_h2_use(void) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, h2_can_be_used);
}

/* What `fetch.http2()` calls, so that only a program that makes one links this file without TLS. */
int64_t sl_fetch_h2_plain(void) {
    sl_fetch_h2_use();
    return 2;
}
