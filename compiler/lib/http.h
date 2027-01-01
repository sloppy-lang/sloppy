/*
 * The C half of `import std/http`: sockets, parsing and limits. Requests are parsed here because Sloppy can't yet look at a
 * string's bytes, and because this allocates nothing until a handler asks for something. Handlers and routes are Sloppy.
 */
#ifndef SLOPPY_HTTP_H
#define SLOPPY_HTTP_H

#include "sloppy.h"

typedef struct HttpConn HttpConn;

/* Where the parts of a request are, as offsets into its head. */
typedef struct HttpHead {
    size_t method_len;
    size_t path_at, path_len;
    size_t query_at, query_len;
    size_t headers_at, headers_len; /* the header lines, ending with their last CRLF */
    int64_t content_length; /* for a chunked body, 0 until all of it has been decoded, and then how long that is */
    bool http10, keep_alive, expect_continue, is_head;
    bool chunked; /* its body is `Transfer-Encoding: chunked`, and it has no `Content-Length` */
    size_t chunked_at, chunked_len; /* where that line is in the head, with its CRLF */
    const char *why; /* for some 400s, what was wrong, which the problem sent for it says as its `detail` */
} HttpHead;

/* How long the head at `data` is, through its blank line. 0 if it's not all here yet, and -400 if a line doesn't end in CRLF.
 * `*from` is where to resume, so a request arriving byte by byte is only looked at once. */
int64_t sl_http_scan_head(const char *data, size_t len, size_t *from);
/* Parses a head sl_http_scan_head found. 0, or the status to reject it with. */
int sl_http_parse_head(const char *data, size_t len, HttpHead *out);

/* Where a chunked body's decoding is, between reads. All zeros to start. */
typedef struct HttpChunks {
    uint64_t left; /* of the chunk being read */
    uint64_t total; /* what's been decoded so far */
    int64_t excess; /* framing beyond what the data so far allows for, as Go counts it */
    size_t scanned; /* how much of the line being read has been looked through for its end */
    size_t trailers; /* how long the trailer section is so far */
    int state;
} HttpChunks;
/* Decodes the chunked body at data[*in, len) in place: what its chunks hold goes to data[*out ...], which is never after *in, and both move on. 0 if it needs
 * more, 1 at its end, with *in where what follows it starts, or the status to refuse it with: 400 for framing that isn't RFC 9112's, 413 once its chunks
 * would hold more than `most`, and 431 for trailers longer than `most_trailers`. */
int sl_http_dechunk(HttpChunks *s, char *data, size_t len, size_t *in, size_t *out, uint64_t most, size_t most_trailers);

/* The listening side. A bound socket is a plain number, so it can cross into a task, and that number is never reused. */
int64_t sl_http_listen(SlString *host, int64_t port, int64_t workers); /* its number, or -errno */
SlString *sl_http_error(int64_t code);
SlString *sl_http_date(int64_t seconds); /* as `Last-Modified` writes it, from seconds since 1970 */
int64_t sl_http_port(int64_t id);
bool sl_http_claim(int64_t id, int64_t max_held); /* before serving, with its `maxBodiesHeld`: false if it's already being served, or closed */
int64_t sl_http_bodies_held(int64_t id); /* the bytes of request bodies it holds now, on all its workers */
int64_t sl_http_accept(int64_t id, int64_t max_connections); /* a descriptor. Parks. -1 once it's stopped or the task is cancelled */
void sl_http_stop(int64_t id);
void sl_http_stop_after(int64_t id, int64_t delay_ms); /* for a stop of the whole program: says so in each response, then stops after the delay. Parks */
void sl_http_look_for_stop(int64_t id); /* when there's no task for sl_http_stop_after: accepting looks for a stop itself */
void sl_http_close_listener(int64_t id);
void sl_http_reject(int64_t id, int64_t fd); /* turns away an accepted connection that didn't get a task */
/* After a stop: lets what's in progress finish, ends what's idle, and returns when they're done or time is up. */
void sl_http_drain(int64_t id, int64_t timeout_ms);

/* TLS. http_tls.c is the only file that knows about OpenSSL, and a program links it, and libssl, only if it reaches sl_http_tls_load. So this file and
 * http.c only see this table, which that call fills in. Nothing here can park: each of these says what it would have to wait for, and the caller waits. */
typedef enum HttpTlsIo { HTTP_TLS_OK, HTTP_TLS_WANT_READ, HTTP_TLS_WANT_WRITE, HTTP_TLS_EOF, HTTP_TLS_FAILED } HttpTlsIo;
typedef struct HttpTlsOps {
    void *(*open)(int64_t config, int fd); /* NULL if there's no memory for it */
    HttpTlsIo (*handshake)(void *session);
    /* `*empty` is whether the socket has nothing more, so that reading again before it says otherwise would only cost a call. */
    HttpTlsIo (*read)(void *session, char *into, size_t room, size_t *got, bool *empty);
    HttpTlsIo (*write)(void *session, const char *from, size_t len); /* all of it, or it must be called again with the same bytes */
    void (*finish)(void *session); /* says it's over, if that can be said without waiting. Saying it twice does nothing */
    void (*close)(void *session);
    bool (*kernel_sends)(void *session); /* whether the kernel encrypts what's written to the socket, as kTLS has it, so sendfile can be used */
    /* `finish` where the kernel encrypts: on the pool, waiting until all that's been written has reached the socket, for `wait_ms` or 5 s at most, whichever is
     * less, and then shutting the socket both ways. Parks */
    void (*finish_sent)(void *session, int64_t wait_ms);
    void (*offer_h2)(int64_t config); /* ALPN offers `h2` first from now on, for a server that speaks it */
} HttpTlsOps;
extern const HttpTlsOps *sl_http_tls_ops;
int64_t sl_http_tls_load(SlString *cert, SlString *key); /* something for sl_http_use_tls, or 0 with sl_http_tls_error saying why */
SlString *sl_http_tls_error(void);
void sl_http_use_tls(int64_t id, int64_t config);

int64_t sl_http_cores(void); /* how many this process may run on */
int64_t sl_http_workers(int64_t id);
bool sl_http_is_stopping(int64_t id);
int64_t sl_http_running(int64_t id); /* how many of its worker threads are still going */
void sl_http_give_up(void);
void sl_http_adopt(int64_t id, int64_t slot); /* on a worker thread: its own part of a listener bound on another thread */
bool sl_http_has_workers(int64_t id);

/* One connection, owned by one task. */
HttpConn *sl_http_open(int64_t id, int64_t fd, int64_t max_head, int64_t max_body, int64_t read_timeout_ms, int64_t idle_timeout_ms);
void sl_http_close(HttpConn *c);
/* Parks until the next request is complete, which is 1. 0 means close, as the client left, and anything else is the status to refuse it with, as the last on
 * this connection, through sl_http_respond. `large` is the routes that read a body over `max_body` for themselves, from sl_http_large_route, or 0 for none: a
 * request for one of those is complete once its head is, with no body, which sl_http_mp_open then reads from the connection. A chunked body for one of them is
 * always left that way, as its length isn't known, and any other is decoded before this returns. */
int64_t sl_http_next(HttpConn *c, int64_t large);
int64_t sl_http_large_route(int64_t before, SlString *method, SlString *pattern); /* `before` and one more */
bool sl_http_large_has(int64_t routes, SlString *method, SlString *pattern);
SlString *sl_http_method(HttpConn *c);
SlString *sl_http_path(HttpConn *c);
SlString *sl_http_query(HttpConn *c);
SlString *sl_http_head(HttpConn *c);
SlString *sl_http_body(HttpConn *c);
/* False if the connection should end: it's not keep-alive, or the client went away while it was being written. */
bool sl_http_respond(HttpConn *c, int64_t status, SlString *headers, SlString *body);
/* A file a response sends, named in a string as http.c says: `p` and a path for `http.file`, or what `.static` found under its directory. */
SlString *sl_http_static_tag(SlString *dir, SlString *name); /* the file's time and size, as `.static` tags it, or NULL if it's not there or not to be served */
SlString *sl_http_static_tags(SlString *dir, SlString *name); /* the same for it and its `.br` and `.gz` copies, as `tag|br|gz`, with nothing for a copy not there */
SlString *sl_http_file_bytes(SlString *file); /* all of it, read now, or nothing */
/* `sl_http_respond` with that file as the body, sent from the file as it goes, so it's never all in memory. A file that isn't there by now, or is shorter than
 * it was before any of it went, gets a 404 instead. */
bool sl_http_respond_file(HttpConn *c, int64_t status, SlString *headers, SlString *body, SlString *file); /* the body instead, if it isn't empty */
void sl_http_sends_files(void); /* called by what makes such a response, so a program that never does has none of what sends one */

/* A response with no end, from a connection's own task and the one it spawns to write it. */
bool sl_http_answering_tls(int64_t serial); /* whether the connection this task is answering is over TLS */
int64_t sl_http_refused(int64_t status); /* how many have been turned away with this status before a handler could see them */
int64_t sl_http_stream_open(SlString *headers, int64_t serial); /* what the rest take, a number so it can cross into a task, or 0 */
bool sl_http_stream_unsent(int64_t stream);
void sl_http_stream_chunked(int64_t stream);
void sl_http_stream_last_chunk(int64_t stream);
void sl_http_stream_rehead(int64_t stream, SlString *headers); /* the header lines its first write sends instead, while none has gone */
void sl_http_stream_trail(int64_t stream, SlString *lines); /* the end, with these trailer lines, once something has gone; over HTTP/2 it's `sl_http_h2_trail` */
int64_t sl_http_now_ms(void);
void sl_http_stream_write(int64_t stream, SlString *text);
void sl_http_stream_wait(int64_t stream);
void sl_http_stream_hang_up(int64_t stream);
void sl_http_stream_end(int64_t stream);

/* A WebSocket, from the connection's task and the handler's: `open` takes the connection, `start` sends the `101`, `read` is the connection's and `send` anyone's. */
int64_t sl_ws_refusal(SlString *method, SlString *head, SlString *origins); /* the status to refuse a handshake with, or 0 */
SlString *sl_ws_chosen(SlString *head, SlString *protocols); /* the subprotocol, or nothing */
SlString *sl_ws_lines(SlString *head, SlString *chosen); /* what its `101` says */
int64_t sl_ws_open(SlString *lines, int64_t serial); /* as sl_http_stream_open */
bool sl_ws_unsent(int64_t sock);
bool sl_ws_stopping(int64_t sock);
bool sl_ws_start(int64_t sock);
bool sl_ws_send(int64_t sock, int64_t opcode, SlString *payload); /* false once it can't */
void sl_ws_close(int64_t sock, int64_t code, SlString *reason);
int64_t sl_ws_read(int64_t sock); /* 1 for text, 2 for binary, or 0 once it's over */
SlString *sl_ws_message(int64_t sock);
#define sl_ws_text sl_ws_message /* a text message, which the reader has checked is UTF-8, so it's a `string` where the other is `Bytes` */
int64_t sl_ws_peer_code(int64_t sock);
SlString *sl_ws_peer_reason(int64_t sock);
void sl_ws_end(int64_t sock);

/* A `multipart/form-data` body, a part at a time, from the task answering the request it came with. `body` is the request's, and if it's a large one still on its
 * connection it's read from there as it arrives. A reader that can't go on says why through `failed`, and then stays that way. */
typedef struct HttpMultipart HttpMultipart;
HttpMultipart *sl_http_mp_open(int64_t serial, SlString *request_head, SlString *body, int64_t max_total, int64_t max_parts, int64_t max_part_head, int64_t timeout_ms, SlString *dir);
void sl_http_mp_free(HttpMultipart *m);
int64_t sl_http_mp_next(HttpMultipart *m); /* 1 at the next part, 0 after the last, -1 once it's failed. Parks */
SlString *sl_http_mp_name(HttpMultipart *m);
SlString *sl_http_mp_filename(HttpMultipart *m); /* or NULL for a part that isn't a file */
SlString *sl_http_mp_type(HttpMultipart *m); /* or NULL */
SlString *sl_http_mp_read(HttpMultipart *m, int64_t most, int64_t which, int64_t limit); /* a piece of this part, or nothing at its end or on a failure. Parks */
SlString *sl_http_mp_save(HttpMultipart *m, int64_t limit); /* the rest of this part as a file, by its path, or nothing on a failure. Parks */
int64_t sl_http_mp_saved_size(HttpMultipart *m);
int64_t sl_http_mp_failed(HttpMultipart *m); /* 0, or which kind */
int64_t sl_http_mp_limit(HttpMultipart *m);
int64_t sl_http_mp_most(HttpMultipart *m);
SlString *sl_http_mp_why(HttpMultipart *m);
void sl_http_mp_end(HttpMultipart *m); /* removes the files it saved, unless they've been moved */
SlString *sl_http_upload_problem(int64_t status, SlString *code, SlString *limit, int64_t most, SlString *detail); /* what a client is sent for an `UploadError` */
/* The same reader for a body read as it is, a piece at a time, for `Incoming`, from any task of its handler's until `end`. `stream` is the connection, or 0 to find it
 * from the request, and `wait_ms` how long a piece may take, or 0 for `readTimeout`. */
HttpMultipart *sl_http_in_open(int64_t stream, int64_t serial, SlString *body, int64_t max_total, int64_t wait_ms);
SlString *sl_http_in_read(HttpMultipart *m, int64_t most); /* what's arrived, up to `most`, or nothing at the end or on a failure. Parks */
void sl_http_in_end(HttpMultipart *m);
SlString *sl_http_in_take(HttpMultipart *m, int64_t most); /* `sl_http_in_read` for gRPC, counted in `maxBodiesHeld` */
void sl_http_in_done(HttpMultipart *m); /* `sl_http_in_end` for gRPC, with what it counted let go */
bool sl_http_in_held_back(HttpMultipart *m); /* whether a piece was refused for `maxBodiesHeld` */
bool sl_http_answering_h2(int64_t serial);
void sl_http_in_pace(HttpMultipart *m, int64_t size, bool once, int64_t gap_ms, int64_t other_ms); /* how long what's still to come of a gRPC request has */

/* Text helpers that don't need the connection, so a `Request` can outlive it. */
bool sl_http_match(SlString *pattern, SlString *path);
SlString *sl_http_param(SlString *pattern, SlString *path, SlString *name);
SlString *sl_http_header(SlString *head, SlString *name);
SlString *sl_http_problem(int64_t status, SlString *title, SlString *detail); /* a problem's JSON, as `http.problemFor` makes it */
SlString *sl_http_own_problem(int64_t status); /* the same, for a status the server gives by itself */
SlString *sl_http_own_problem_saying(int64_t status, SlString *detail); /* and why */
SlString *sl_http_client_address(int64_t serial); /* or nothing */
int64_t sl_http_serial(HttpConn *c); /* a new number for the request it has just read */
bool sl_http_asked(int64_t serial, SlString *method, SlString *path); /* whether that request still has this method and path */
int64_t sl_http_route_note(SlString *method, SlString *pattern, int64_t index); /* a number for a route a filter is around, from 1 */
SlString *sl_http_route_method(int64_t id);
SlString *sl_http_route_pattern(int64_t id);
int64_t sl_http_route_index(int64_t id);
int64_t sl_http_cross_site(SlString *method, SlString *head); /* 0, or why a page on another site can't send this */
SlString *sl_http_cross_site_problem(int64_t why, SlString *shown); /* the 403 that says so, if `shown` is the usual one */
SlString *sl_http_header_all(SlString *head, SlString *name); /* every value of that name, with commas between, or NULL if there are none */
SlString *sl_http_header_name(SlString *head, int64_t index);
SlString *sl_http_header_value(SlString *head, int64_t index);
SlString *sl_http_query_param(SlString *query, SlString *name);
SlString *sl_http_json_string(SlString *text);
SlString *sl_http_problem_beside(SlString *problem, SlString *written); /* an error's own members after a problem's four: see `errorProblem` */
bool sl_http_header_ok(SlString *name, SlString *value);
SlString *sl_http_trailed(SlString *spec, SlString *line); /* a response's file spec with a trailer line added in front: see `open_named` */
SlString *sl_http_answering_protocol(int64_t serial); /* "2" or "1.1" */

/*
 * HTTP/2, in http_h2.c, which only a program that serves it builds and links: one that reaches `sl_http_h2_start`. A connection's own task runs the frames, and each
 * stream's request is handed out as a number for a task of its own to answer.
 */
void sl_http_h2_allow(HttpConn *c); /* this connection may become HTTP/2, if it starts with the preface */
bool sl_http_h2_preface(HttpConn *c); /* after `sl_http_next` refused what it read: whether that was HTTP/2's preface */
void sl_http_h2_offer(int64_t id); /* over TLS, ALPN offers `h2` */
int64_t sl_http_h2_start(int64_t max_streams, int64_t max_buffered); /* takes over the connection this task is answering; 0 if there's no memory for it */
int64_t sl_http_h2_next(int64_t conn); /* parks: the next stream whose head is in, or 0 once the connection is over */
void sl_http_h2_refused(int64_t stream); /* its task couldn't start */
void sl_http_h2_done(int64_t stream); /* its task is finished with it */
void sl_http_h2_end(int64_t conn); /* after every stream's task has finished */
int64_t sl_http_h2_body(int64_t stream, int64_t large); /* parks until the body's all in: 1, 0 if the stream's gone, or a status to refuse it with */
SlString *sl_http_h2_method(int64_t stream);
SlString *sl_http_h2_path(int64_t stream);
SlString *sl_http_h2_query(int64_t stream);
SlString *sl_http_h2_head(int64_t stream);
SlString *sl_http_h2_bytes(int64_t stream);
int64_t sl_http_h2_serial(int64_t stream); /* `sl_http_serial` for its request */
void sl_http_h2_watch(int64_t stream, int64_t gone); /* the request's `gone`, a held `SlCancel`, cancelled if the client resets the stream */
void sl_http_h2_respond(int64_t stream, int64_t status, SlString *headers, SlString *body, SlString *file);
void sl_http_h2_trail(int64_t stream, SlString *lines); /* `sl_http_stream_trail` over HTTP/2, apart so only a program that reaches it has it */

/* A prebuilt driver supplies these too, since its callers don't include this header. */
#ifdef SLOPPY_HTTP_PREBUILT
#define SL_HTTP_LOCAL
#define SL_HTTP_INLINE
#else
#define SL_HTTP_LOCAL static __attribute__((noinline, unused))
#define SL_HTTP_INLINE static inline
#endif

/* `http`'s line on standard error for a handler's error that isn't an `HttpError`, with what `whatFailed` says of it. */
SL_HTTP_LOCAL void sl_http_failed(SlString *what) {
    static const char said[] = "a request failed, and it got a 500 because this isn't an `HttpError`: ";
    flockfile(stderr);
    fwrite(said, 1, sizeof said - 1, stderr);
    fwrite(what->bytes, 1, (size_t)what->len, stderr);
    fputc('\n', stderr);
    funlockfile(stderr);
}

/* What standard error gets of an error, from its type's or variant's name as `shape.nameOf` and `nameOfValue` write it, as `xml.Position` or
 * `Odd.Up`, and what `debug` wrote of it: the name, then the text after the name it starts with as `debug` writes one, unqualified and without
 * type arguments, followed by ` {`, `(` or nothing, as `xml.Position { line: 3 }`, and otherwise `name: text`, as for a type with a `toString`
 * of its own. So an error is said the same whether it's held as an interface or not. `http` and `grpc`'s `whatFailed` call it, once in a
 * program however many types of error it logs, and only a program that logs one has it. */
SL_HTTP_LOCAL SlString *sl_http_named(SlString *name, SlString *text) {
    const char *end = memchr(name->bytes, '<', (size_t)name->len), *bare;
    if (!end) end = name->bytes + name->len;
    for (bare = end; bare > name->bytes && bare[-1] != '.';) bare--;
    const size_t n = (size_t)(end - bare), had = (size_t)name->len;
    const int starts = (size_t)text->len >= n && memcmp(text->bytes, bare, n) == 0 && ((size_t)text->len == n || text->bytes[n] == ' ' || text->bytes[n] == '(');
    if (starts && n == had) {
        sl_retain(text);
        return text;
    }
    const size_t skip = starts ? n : 0, gap = starts ? 0 : 2, len = had + gap + (size_t)text->len - skip;
    char *joined = sl_buf_alloc(len + 1);
    if (!joined) __builtin_abort();
    memcpy(joined, name->bytes, had);
    memcpy(joined + had, ": ", gap);
    memcpy(joined + had + gap, text->bytes + skip, (size_t)text->len - skip);
    joined[len] = 0;
    return sl_string_take(joined, (int64_t)len);
}

/* A 405's `Allow` so far, as `GET, POST`, with `method` after it unless it's there already, as two routes on a pattern can have the same method. Here rather than in
 * http.c, so it's built with the program, which every server is: the libraries' C keeps an unwind table for each function, even in a stripped build. */
SL_HTTP_INLINE SlString *sl_http_allowing(SlString *allowed, SlString *method) {
    for (const char *at = allowed->bytes, *end = at + allowed->len; at < end;) {
        const char *comma = memchr(at, ',', (size_t)(end - at));
        const char *stop = comma ? comma : end;
        if (stop - at == method->len && memcmp(at, method->bytes, (size_t)method->len) == 0) {
            sl_retain(allowed);
            return allowed;
        }
        at = stop + 2;
    }
    const size_t had = allowed->len > 0 ? (size_t)allowed->len + 2 : 0, len = had + (size_t)method->len;
    char *joined = sl_buf_alloc(len + 1);
    if (!joined) __builtin_abort();
    memcpy(joined, allowed->bytes, (size_t)allowed->len);
    memcpy(joined + allowed->len, ", ", had - (size_t)allowed->len);
    memcpy(joined + had, method->bytes, (size_t)method->len);
    joined[len] = 0;
    return sl_string_take(joined, (int64_t)len);
}
#undef SL_HTTP_LOCAL
#undef SL_HTTP_INLINE

#ifdef SLOPPY_HTTP_INTERNAL
/* What http.c and http_h2.c share, which generated code never sees. */
struct SlTask;
struct HttpConn {
    int fd;
    int64_t id;
    HttpConn *prev, *next; /* the ones on this listener, for stopping it */
    void *tls; /* its side of sl_http_tls_ops, if this listener has TLS */
    bool tls_ready; /* the handshake is over */
    bool idle; /* waiting for a request that hasn't started */
    bool must_wait; /* the last read drained the socket, so reading again before an edge would only say EAGAIN */
    int burst;
    int64_t unsent_seen; /* how much was queued for the client when a send last looked, or -1: see `note_taken` */
    bool chunked; /* each write goes out as a chunk */
    bool writing; /* in a stream: someone's waiting for room to send, and nobody else can wait for that, or go between the bytes of what they're sending */
    struct SlTask *task; /* its owner, which is how what a handler calls finds the connection */
    SlString *stream_head; /* in a stream: the headers for what's first sent, and until then it could still be another response */
    struct HttpSocket *ws; /* a WebSocket's reader and how it's closing, once this connection is one */
    char *buf;
    size_t cap, pos, len, scanned;
    size_t head_len, consumed;
    HttpHead head;
    int64_t max_head, max_body, read_timeout_ms, idle_timeout_ms;
    /* A chunked body's decoding, and where what it's decoded to so far ends, from `pos`: just after the head to start with. It's kept so that what's still to be
     * decoded starts right there too, so the buffer holds the head, the body so far, and at most the start of a line or, once the body's over, what's after it. */
    HttpChunks chunks;
    size_t body_end;
    /* How much hasn't been taken yet of a body over `max_body` that was left for its route to read a piece at a time. For a chunked one, it isn't known, and
     * this is INT64_MAX until the request is over. */
    int64_t large;
    bool large_taken, large_keep_alive; /* a reader has it, and whether the connection goes on once all of it has been read */
    uint64_t large_id; /* which such body this is, of all there have been, so a reader kept past its request can't take another for its own */
    int64_t held; /* of its request's body, as its server's `maxBodiesHeld` counts it: see `hold` in http.c */
    /* Last, so that what's above stays where every server has it. */
    bool h2_ok; /* it may become HTTP/2 */
    struct H2Stream *h2s; /* for an HTTP/2 stream's request, which this only holds: its task answers through http_h2.c */
    struct SlChan *write_turn; /* in a stream: what those waiting for `writing` wait on, once one has had to */
    int write_waiting;
    int64_t serial; /* the number of the request it's answering: see `sl_http_serial` */
    char *body; /* a counted body, read into a block of its own, until `sl_http_body` hands it over: see `read_counted` */
};

typedef enum Filled { FILL_DATA, FILL_EOF, FILL_TIMEOUT, FILL_GONE, FILL_TOO_LARGE } Filled;

/* What http.c asks of http_h2.c for a stream's request, set when that's linked. */
typedef struct HttpH2Ops {
    int64_t (*stream_open)(HttpConn *c, SlString *headers);
    void (*stream_write)(HttpConn *c, SlString *text);
    void (*stream_wait)(HttpConn *c);
    void (*stream_hang_up)(HttpConn *c);
    void (*stream_end)(HttpConn *c, bool finished);
    /* More of a body left for its route, after what's in `buf`, of which all there's been can be `most`. At its end, `large` is what's left of it. */
    Filled (*fill)(HttpConn *c, uint64_t deadline, int64_t most);
    /* For gRPC's count of what it holds: what the stream's window lets its client send now, and of `want` counted ahead of what's arrived for the stream,
     * where it had `had`, what's granted in its connection's count: all of it while that's within the connection's `maxBuffered`, or the stream is the only
     * one counting, and otherwise what fits. */
    int64_t (*window)(HttpConn *c);
    int64_t (*reserve)(HttpConn *c, int64_t want, int64_t had);
} HttpH2Ops;
extern const HttpH2Ops *sl_http_h2_ops;

/* http.c's, for http_h2.c. */
extern bool (*sl_http_large_taker)(HttpConn *c, int64_t routes);
bool sl_http_stopping(int64_t id);
/* The server's budget for request bodies, as `hold` in http.c has it, for a stream's: `more` bytes held, or given back when it's negative, whether what's held is
 * past the budget with some of it not the stream's own `mine`, and its request's `held` given back. */
void sl_http_held_more(HttpConn *c, int64_t more);
bool sl_http_over_budget(HttpConn *c, int64_t mine);
void sl_http_unhold(HttpConn *c);
void sl_http_count_refused(int status, int64_t by);
SlString *sl_http_date_now(void); /* as a response's `Date` says it */
/* Reads what the client sends and throws it away, until it's gone, the deadline (0 for none), or the task is cancelled, giving others a turn after each read
 * that got something. Parks */
void sl_http_discard_reads(int fd, uint64_t deadline);
/* The file a response names, opened, with its size, and its head made again if the file changed since: see `respond_file`. -1 if it's gone. */
int sl_http_open_file(SlString *spec, SlString **headers, int64_t *size);
/* The trailers a spec names, and the rest of it after them, which may name a file. */
const char *sl_http_trailers(SlString *spec, size_t *len, SlString *rest);
#endif

#endif
