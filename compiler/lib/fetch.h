/*
 * The C half of `import std/fetch`: URLs, connections, the pool, the parser and limits. It's in C for the same reason as http.c, and because the parts a hostile server
 * reaches first want an allocation-free parser that can be fuzzed alone. What a program calls, and what `Failure` means, are in fetch.slop.
 */
#ifndef SLOPPY_FETCH_H
#define SLOPPY_FETCH_H

#include "tasks.h"

typedef struct FetchCall FetchCall;

/* What went wrong, which fetch.slop turns into a `Failure`. */
enum {
    FETCH_OK,
    FETCH_BAD_REQUEST,
    FETCH_DNS,
    FETCH_REFUSED,
    FETCH_UNREACHABLE,
    FETCH_TIMEOUT_CONNECT,
    FETCH_TIMEOUT_REQUEST,
    FETCH_TLS,
    FETCH_BROKEN,
    FETCH_TOO_LARGE_HEAD,
    FETCH_TOO_LARGE_BODY,
    FETCH_CLOSED,
    FETCH_DECLINED, /* a WebSocket was asked for, and something other than a `101` came back */
};

/* A URL taken apart. `host` is lower case, without any brackets. The target is what goes on the request line, as an offset into the URL, and it may need a `/` in front. */
typedef struct FetchUrl {
    bool https, host_is_ip;
    char host[256];
    size_t authority_at, authority_len; /* the host and port as written, for `Host` */
    int port;
    size_t target_at, target_len;
    bool target_needs_slash;
} FetchUrl;

/* What a response's head says. Offsets are into that head. */
typedef struct FetchHead {
    int status;
    size_t lines_at, lines_len; /* the header lines, ending with their last CRLF */
    int64_t content_length;
    bool has_length, chunked, keep_alive, http10;
} FetchHead;

/* Where a chunked body has got to, so it can arrive in pieces of any size. */
typedef struct FetchChunks {
    int state, ext; /* `ext` is where in an extension the line before a chunk is */
    uint64_t size; /* of this chunk, and then what's left of it */
    size_t line, trailers, digits;
    uint64_t excess; /* framing past what the data so far allows for, as http.c counts it */
    bool done;
    const char *tail; /* the trailer lines the last call read, each ending in CRLF, as a run of what it was given */
    size_t tail_len;
} FetchChunks;

/* The most header lines a response's head can have over HTTP/1.1. The server takes 100, and Python's client too, so this is generous for any server, and few
 * enough that looking through all of them is quick. */
#define FETCH_MAX_HEADERS 256

/* These only look at what they're given. Each returns NULL when all's well, or what's wrong in words that quote nothing from the server. */
const char *sl_fetch_parse_url(const char *url, size_t len, FetchUrl *out);
/* How long the head at `data` is, through its blank line. 0 if it's not all here yet, and -1 if a line doesn't end in CRLF. `*from` is where to resume. */
int64_t sl_fetch_scan_head(const char *data, size_t len, size_t *from);
const char *sl_fetch_parse_head(const char *data, size_t len, FetchHead *out);
/* Takes what it can of `data`, and sets `*used` to how much. If that ended in a run of the body, `*body` and `*body_len` are that run. */
const char *sl_fetch_chunks(FetchChunks *s, const char *data, size_t len, size_t max_trailers, size_t *used, const char **body, size_t *body_len);

/* One request, owned by one task. Making one doesn't park and running it does, so a `defer` can be in place in case it's cancelled. */
FetchCall *sl_fetch_new(SlString *method, SlString *url);
void sl_fetch_free(FetchCall *c);
/* `if_absent` is for defaults, which give way to one of that name already there. A bad one is remembered, and `run` then does nothing. */
void sl_fetch_add_header(FetchCall *c, SlString *name, SlString *value, bool if_absent);
void sl_fetch_run(FetchCall *c, int64_t tls_config, SlString *body, int64_t connect_ms, int64_t total_ms, int64_t max_head, int64_t max_body, int64_t max_idle, int64_t idle_ms);
/* Before `run`: `length` bytes of the file at `path`, from `offset`, go into the body `at` bytes into what `run` is given, read from the file as they're sent, so
 * they're never all in memory. A `length` under zero is the rest of the file as it is now. They're added in the order they go. One that can't be opened, or is
 * shorter than that, is remembered, and `run` then does nothing. */
void sl_fetch_add_file(FetchCall *c, int64_t at, SlString *path, int64_t offset, int64_t length);
/* A body that's given a piece at a time, in place of `run`. `begin` connects and sends the head, saying the body is `length` bytes, or that it comes in chunks if
 * that's under zero. `push` sends one piece, while `wants` says there's any use in another: it stops being so once the request has failed, or the server has
 * answered without waiting for the rest. `fail` is for whoever makes the pieces having failed. `end` says the body is over and reads the response, as `run` does,
 * or ends the request as a failure if what was given isn't `length` bytes. A request sent this way is never sent twice here: whoever made its body would have
 * to make it again, and only the program can say that it would come out the same. */
void sl_fetch_begin(FetchCall *c, int64_t tls_config, int64_t length, int64_t connect_ms, int64_t total_ms, int64_t max_head, int64_t max_body, int64_t max_idle, int64_t idle_ms);
/* After `begin`: whether the body goes alongside its answer, which is a streamed answer over HTTP/2. Then a task of its own makes the body, with `push` and
 * `end` as ever, and the task that began waits for the answer's head with `answer` and reads it with `next` meanwhile. Over HTTP/1.1 the body goes first, as
 * a server there reads all of a request before it answers. */
bool sl_fetch_alongside(FetchCall *c);
void sl_fetch_answer(FetchCall *c);
/* Before `begin`, for a library's stream whose answer can go on for ever, as gRPC's do: a body that goes alongside doesn't wait for the answer's head, which
 * `answer` waits for, and once that's in the request has no more limit on its time. */
void sl_fetch_open_ended(FetchCall *c);
bool sl_fetch_unanswered(FetchCall *c); /* one of those, whose answer is still to be waited for */
/* What makes the body holds a hold of its own on the request, as a number that can cross into a task of its own, and these take that. So letting go of the
 * answer is seen while the body's still going: that resets the stream, stops what's making the body with the `Cancel` given to `stop_sending_with`, and the
 * request is freed once the sending side has let go too. */
int64_t sl_fetch_sender(FetchCall *c);
void sl_fetch_sending_free(int64_t sending);
void sl_fetch_stop_sending_with(FetchCall *c, int64_t held_cancel);
bool sl_fetch_wants(int64_t sending);
void sl_fetch_push(int64_t sending, SlString *piece);
void sl_fetch_fail(int64_t sending, SlString *why);
/* What makes a body alongside its answer panicked on its own task: the request fails, and the task reading the answer panics with `why` where it next asks,
 * as it would have if `make` had run on it. */
void sl_fetch_panicked(int64_t sending, SlString *why);
void sl_fetch_end(int64_t sending);
/* For whoever makes the pieces, which C can't stop: how long the request has left, and that it was stopped when that ran out. */
int64_t sl_fetch_time_left_ms(int64_t sending);
void sl_fetch_out_of_time(int64_t sending);
int64_t sl_fetch_kind(FetchCall *c);
SlString *sl_fetch_why(FetchCall *c);
SlString *sl_fetch_host(FetchCall *c);
int64_t sl_fetch_port(FetchCall *c);
bool sl_fetch_responded(FetchCall *c);
int64_t sl_fetch_status(FetchCall *c);
SlString *sl_fetch_head(FetchCall *c); /* the header lines, once */
SlString *sl_fetch_body(FetchCall *c); /* once */
SlString *sl_fetch_trailers(FetchCall *c); /* the trailer lines, as the head's are, once the body has ended */
SlString *sl_fetch_method(FetchCall *c);
SlString *sl_fetch_shown_url(FetchCall *c); /* without its query, which can hold a key */
int64_t sl_fetch_took_ms(FetchCall *c);
/* Before `run`: `run` then returns once the head is in, and the body is read a piece at a time with `next`, which gives "" at the end. */
void sl_fetch_stream(FetchCall *c);
SlString *sl_fetch_next(FetchCall *c);
void sl_fetch_unlimit(FetchCall *c); /* after `run` of a stream: no more limit on its time */
int64_t sl_fetch_spread(int64_t ms); /* a number from `ms / 2` to `ms`, picked at random, for spreading an event stream's waits */
bool sl_fetch_reused(FetchCall *c);
bool sl_fetch_retried(FetchCall *c);
/* Before `run`: 0 for HTTP/1.1 whatever the server offers, 1 for HTTP/2 to a server over TLS that chooses it, and 2 for that and HTTP/2 by prior knowledge for
 * `http://`, which only a program that reached `sl_fetch_h2_plain` asks for. */
void sl_fetch_versions(FetchCall *c, int64_t which);
int64_t sl_fetch_h2_plain(void); /* 2, for `sl_fetch_versions`, from fetch_h2.c, and what links it without TLS */
int64_t sl_fetch_protocol(FetchCall *c); /* what the response came over: 10, 11 or 20, and 0 if there wasn't one */

void sl_fetch_close_idle(void);

SlString *sl_fetch_header(SlString *head, SlString *name);
SlString *sl_fetch_header_name(SlString *head, int64_t index);
SlString *sl_fetch_header_value(SlString *head, int64_t index);

/* TLS. fetch_tls.c is the only file that knows about OpenSSL, and a program links it, and libssl, only if it reaches sl_fetch_tls_config. So this file and fetch.c only see this
 * table, which that call fills in. Nothing here parks but `ready`: each of the others says what it would have to wait for, and the caller waits. */
typedef enum FetchTlsIo { FETCH_TLS_DONE, FETCH_TLS_WANT_READ, FETCH_TLS_WANT_WRITE, FETCH_TLS_EOF, FETCH_TLS_CUT_SHORT, FETCH_TLS_FAILED } FetchTlsIo;
typedef enum FetchTlsIdle { FETCH_IDLE_QUIET, FETCH_IDLE_DATA, FETCH_IDLE_CLOSED } FetchTlsIdle;
typedef struct FetchTlsOps {
    /* Loads what it takes to check certificates, off the scheduler, the first time it's asked. False, with `why`, if it can't, and SL_FD_TIMEOUT or the like in `*waited` if that's why. */
    bool (*ready)(int64_t config, uint64_t deadline, char *why, size_t room, SlFdWait *waited);
    /* `offer_h2` is whether HTTP/2 is offered along with HTTP/1.1, and `spoke_h2` whether that's what the server chose, once the handshake's done. */
    void *(*open)(int64_t config, int fd, const char *host, bool host_is_ip, bool offer_h2, char *why, size_t room);
    bool (*spoke_h2)(void *session);
    FetchTlsIo (*handshake)(void *session, char *why, size_t room);
    /* `*empty` is whether the socket has nothing more, so that reading again before it says otherwise would only cost a call. */
    FetchTlsIo (*read)(void *session, char *into, size_t room, size_t *got, bool *empty, char *why, size_t why_room);
    FetchTlsIo (*write)(void *session, const char *from, size_t len, char *why, size_t room); /* all of it, or it must be called again with the same bytes */
    FetchTlsIdle (*idle)(void *session); /* whether anything has come in since the last response */
    void (*finish)(void *session); /* says it's over, if that can be said without waiting */
    void (*close)(void *session);
} FetchTlsOps;
extern const FetchTlsOps *sl_fetch_tls_ops;
int64_t sl_fetch_tls_config(SlString *ca_file); /* a trust set's number, for sl_fetch_run. An empty name means the system's certificates. It fills in `sl_fetch_tls_ops`, doesn't park, and reads nothing yet */

/* A connection. For HTTP/1.1 it carries one request at a time, and is kept in a list between them. */
typedef struct FetchConn FetchConn;
struct FetchConn {
    int fd;
    void *tls;
    char *host;
    int port;
    int64_t tls_config; /* 0 for plain, and part of what says which connections are the same */
    char *buf;
    size_t cap, pos, len;
    bool must_wait; /* the last read drained the socket, so reading again before an edge would only say EAGAIN */
    uint64_t idle_until;
    FetchConn *prev, *next;
    void *h2; /* what fetch_h2.c keeps for one that speaks HTTP/2, which can have many requests on it at once */
};

/* Where a task waits on a request over HTTP/2: the task reading its answer, and the one sending a body alongside it, each wait apart. `changed` is that
 * there's something on its stream it was waiting for. */
typedef struct FetchWaiter {
    SlChan *wake;
    bool parked, draining, changed;
} FetchWaiter;

struct FetchCall {
    char *url;
    size_t url_len;
    FetchUrl parsed;
    char *method;
    size_t method_len;
    bool is_head, idempotent, wants_length;
    char *lines; /* what was given as headers, ready to send */
    size_t lines_len, lines_cap;
    bool has_host;
    char *request;
    size_t request_len;
    uint64_t started, connect_by, finish_by;
    int64_t connect_ms, max_head, max_body, max_idle, idle_ms;

    /* Files that go into the body as it's sent, and how long they are together. */
    struct FetchFile *files;
    size_t file_count;
    uint64_t files_len;
    char *file_piece; /* where a run of one is read to */

    /* A body given a piece at a time: how long it said it would be, or under zero, how much has been given, and how sending it has gone, which is MOVED_DATA
     * while more is wanted. Over HTTP/1.1 `up` is the connection it's going up on, and over HTTP/2 it's on `stream`. `held` is the piece that made it as long as it
     * said, which waits for `end`, so a body that turns out to be longer is never one the server has all of. */
    bool pushing;
    int64_t push_length;
    uint64_t pushed;
    int up_moved;
    FetchConn *up;
    int64_t up_config;
    SlString *held;
    /* While a body goes up: how much has gone since what the server has said was last looked at, and over HTTP/1.1 that a response under 300 is already
     * waiting to be read, so there's nothing more to look for. */
    bool head_waiting;
    size_t since_look;

    bool reused, retried, responded;
    bool upgrade; /* asking for a WebSocket, so a `101` is the answer it wants */
    struct FetchSocket *socket; /* what that opened, until it's taken */
    size_t burst;
    int64_t kind;
    char why[256];

    FetchHead head;
    SlString *head_text;
    char *body;
    size_t body_len, body_cap;
    char *trailers; /* as received, in lines as the head's are */
    size_t trailers_len;
    int64_t took_ms;

    /* A body read as it comes, after the head: the connection it's on, whether that can be kept for another request once the body has ended as it should, how
     * it ends, and how much has come. */
    bool streaming, stream_keeps;
    FetchConn *open;
    int stream_end;
    uint64_t left;
    FetchChunks chunks;
    uint64_t streamed;

    /* HTTP/2: whether it's wanted and can be had, whether it's wanted without TLS, the stream this is on, how many times a server has said it never looked at this,
     * and what parks the task reading the answer, and the one sending a body alongside it, when another is doing the connection's reading or writing. */
    bool http1_only, h2_ok, h2_plain, was_h2;
    int resent, dial_waits; /* waits for another task's connecting that ended with no connection made */
    uint64_t dial_seen; /* the latest of other tasks' connecting that this has waited on, which it won't wait on again */
    void *stream;
    FetchWaiter waiter, sender;
    void *dial;
    FetchCall *next_waiting;

    /* A body going alongside its answer: that it is, that the answer's head isn't waited for, how many handles the sending task holds, that the answer's
     * side has let go, and the sending task's `Cancel`. */
    bool alongside, open_ended, orphaned;
    char *panicked; /* what that task's panic said, for the answer's side to panic with, until it has */
    int holds;
    SlCancel *stop_sending;

    /* Over HTTP/2, waiting for a stream on a connection that has as many as it allows: the connection, whether a stream there has been kept for this, and
     * its place in line, from when it first waited or had a stream, so that one whose kept stream the server's limit took back, or that's sent again,
     * goes back where it was. */
    void *queued_on;
    bool handed;
    uint64_t ticket;
    void *reads; /* while it waits for a stream, the connection it's reading for everyone, which can be another to the same place */
    void *task; /* the task that asked, which is the one that reads a stream's answer */
};

/* How reading or writing went. When it's a request's body being written, MOVED_EOF is that no more of it is wanted, though nothing failed: the server has
 * answered already, or over HTTP/2 its stream has ended. */
typedef enum Moved { MOVED_DATA, MOVED_EOF, MOVED_CUT_SHORT, MOVED_TIMEOUT, MOVED_GONE, MOVED_TLS, MOVED_CANCELLED } Moved;
/* How a request went on one connection. STALE: the connection closed without a word before anything came back. AGAIN: the server says it never looked at the request.
 * HTTP1: the server wants it asked over HTTP/1.1. */
typedef enum Exchanged { EXCHANGED, EXCHANGE_FAILED, EXCHANGE_STALE, EXCHANGE_STREAMING, EXCHANGE_AGAIN, EXCHANGE_HTTP1 } Exchanged;
/* What's been found out about a host, port and trust: that it chose HTTP/1.1 when offered both, or that it said something has to be asked that way. */
enum { FETCH_PLACE_UNKNOWN, FETCH_PLACE_HTTP1, FETCH_PLACE_HTTP1_REQUIRED };

/* A body with files in it, which only a program that sends one has: `sl_fetch_add_file` fills this in. */
typedef struct FetchFile {
    int fd;
    uint64_t at, from, len; /* how far into the rest of the body it goes, where in the file it starts, and how much of the file it is */
} FetchFile;
typedef struct FetchFileOps {
    /* The next run of the whole body from `at`, at most `most` long: how long it is, with `*piece` at it until this is next called, or 0 having said why not. It
     * can park, to read a file. */
    size_t (*piece)(FetchCall *c, SlString *body, uint64_t at, size_t most, const char **piece);
    Moved (*send)(FetchCall *c, FetchConn *conn, SlString *body); /* the request and all of its body, over HTTP/1.1 */
    void (*done)(FetchCall *c);
} FetchFileOps;
extern const FetchFileOps *sl_fetch_file_ops;
/* How much of a body is read from a file, and sent, at a time. */
#define FETCH_FILE_PIECE 65536

/* What fetch.c has that fetch_h2.c uses. */
void sl_fetch_say(FetchCall *c, int64_t kind, const char *why);
bool sl_fetch_body_room(FetchCall *c, size_t want); /* room for that much more of a body, or false having said it's too large */
void sl_fetch_idle_put(FetchConn *conn, const FetchCall *c); /* kept for later, or closed if there are enough */
void sl_fetch_conn_destroy(FetchConn *conn); /* says goodbye, closes it and frees it */
SlString *sl_fetch_empty(void);

/*
 * HTTP/2. fetch_h2.c is linked along with fetch_tls.c, or by `sl_fetch_h2_plain` for prior knowledge without TLS, so a program with neither has none of it. Both
 * have `sl_fetch_h2_use` fill this in, and it's read only for a request that has one of the two. A connection that speaks it has `h2` set, and is in the idle list
 * only while it has no streams.
 */
typedef struct FetchH2Ops {
    /* Whether `c` would have HTTP/2, once `max_idle` is set: over TLS, offered to a server that may choose it, and without TLS, by prior knowledge. `chosen` is
     * whether a new connection for it speaks HTTP/2. */
    bool (*wanted)(const FetchCall *c, int64_t config);
    bool (*chosen)(FetchConn *conn);
    /* A connection to where `c` is going that has room for another stream, and nobody waiting for one, or NULL. */
    FetchConn *(*find)(FetchCall *c, int64_t config);
    /* If a connection to the same place takes no more streams for now, waits there for one, for as long as the request has. If another task is connecting
     * there, waits for it, for part of the time allowed to connect and at most twice per request. Either says to look again, unless `c` has failed. */
    bool (*wait_for_dial)(FetchCall *c, int64_t config);
    void (*dialing)(FetchCall *c, int64_t config, bool begun);
    /* What's remembered about where `c` is going, as one of FETCH_PLACE_* kept for a while, and remembering something new. */
    int (*knows)(const FetchCall *c, int64_t config);
    void (*learned)(const FetchCall *c, int64_t config, int what);
    /* Takes a new connection that chose HTTP/2 as far as the server's SETTINGS. False, having said why, with the connection closed. */
    bool (*start)(FetchCall *c, FetchConn *conn);
    /* A request over HTTP/2 is three steps, so that its body can come from memory, from a file, or from the program a piece at a time, all by one way of sending.
     * `open` starts its stream and adds its head, saying the body is `length` bytes, or saying nothing of its length if that's under zero. It doesn't park.
     * `data` sends a run of the body within the windows the server has given, parking until there's room, and with `ends` it's the last. MOVED_DATA is that
     * it's all gone or waiting to go, MOVED_EOF that the stream doesn't want the rest, and anything else is why it stopped.
     * `close` takes how that went, sees what's waiting out, waits for the response, and resets the stream if anything went wrong. */
    void (*open)(FetchCall *c, FetchConn *conn, int64_t length);
    Moved (*data)(FetchCall *c, const char *from, size_t len, bool ends);
    Exchanged (*close)(FetchCall *c, Moved moved);
    SlString *(*next)(FetchCall *c);
    void (*abandon)(FetchCall *c); /* resets its stream if it's still open, and releases it */
    bool (*usable)(FetchConn *conn); /* for one that's been idle: reads what's arrived since, without waiting */
    void (*release)(FetchConn *conn, bool goodbye); /* the idle list is done with it. Without `goodbye` nothing's written and nothing's closed, which is for after a fork */
} FetchH2Ops;
extern const FetchH2Ops *sl_fetch_h2_ops;
void sl_fetch_h2_use(void);

/* For a body going alongside its answer, `close` is two: `sent` is the sending task's, which sees the end of the body out, or resets the stream if sending
 * failed, and waits for nothing of the answer, and `answer` is the reading task's, which waits for the answer's head. `stop` resets the stream if it's still
 * open, and keeps it. They're apart from `sl_fetch_h2_ops`, and only what sends a body alongside names them, so a program that never does has none of them.
 * It's weak, as a program without fetch_h2.c has none, and then never has a body alongside its answer either. */
typedef struct FetchH2Alongside {
    void (*sent)(FetchCall *c, Moved moved);
    Exchanged (*answer)(FetchCall *c);
    void (*stop)(FetchCall *c);
} FetchH2Alongside;
extern const FetchH2Alongside sl_fetch_h2_alongside __attribute__((weak));
/* A request on a stream has lost its limit on its time, which can leave its connection no longer worth waiting on. Weak, as only fetch_h2.c makes a stream. */
void sl_fetch_h2_unlimited(FetchCall *c) __attribute__((weak));

/* A WebSocket's client end. `open` runs the handshake on a call made like any other, and `take` returns what it opened as a number that can cross into a task. */
void sl_fetch_ws_open(FetchCall *c, int64_t tls_config, SlString *protocols, int64_t connect_ms, int64_t total_ms, int64_t max_head, int64_t max_message);
int64_t sl_fetch_ws_take(FetchCall *c);
SlString *sl_fetch_ws_protocol(int64_t sock);
bool sl_fetch_ws_send(int64_t sock, int64_t opcode, SlString *payload);
void sl_fetch_ws_close(int64_t sock, int64_t code, SlString *reason);
int64_t sl_fetch_ws_read(int64_t sock); /* 1 for text, 2 for binary, or 0 once it's over */
SlString *sl_fetch_ws_message(int64_t sock);
#define sl_fetch_ws_text sl_fetch_ws_message /* a text message, which the reader has checked is UTF-8, so it's a `string` where the other is `Bytes` */
int64_t sl_fetch_ws_peer_code(int64_t sock);
SlString *sl_fetch_ws_peer_reason(int64_t sock);
void sl_fetch_ws_free(int64_t sock); /* nothing, for 0 */

#endif
