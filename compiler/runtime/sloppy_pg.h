/* PostgreSQL for generated code, on top of libpq. It's only included by programs that use SQL.

   Each query in a program has a number, and is prepared the first time a connection runs it. That's also when
   the columns the compiler worked out from the schema are compared with what the server says, so a schema that
   has moved on gives a clear error rather than a confusing one later.

   Why it's all in a header: the compiler carries it (`program.odin`) and writes it into the cache, and each program compiles it inside its own
   generated C, under that program's `#define`s. `SLOPPY_USES_TASKS`, which `codegen.odin` writes before any header in a program with tasks, decides
   how a call waits, and `SLOPPY_USES_NOTIFY`, in a program that imports `notify`, is the only one with what a listening connection needs. Every function
   is `static`, so what a program never reaches drops out of it. `import std/dynamicsql` includes it a second time,
   in `lib/sl_dynamicsql_postgres.c`, which is always compiled with `-DSLOPPY_USES_TASKS`, since the library is `on_tasks` in `libraries.odin`. That's
   safe only because `main.odin` leaves an `on_tasks` library out of a program without tasks, so both copies always wait the same way. It's also why
   the globals below are `weak`: the two copies share one of each, and the code that asks why a connect failed may be in the other C file. */
#ifndef SLOPPY_PG_H
#define SLOPPY_PG_H
#include <libpq-fe.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <poll.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

/* A program with tasks doesn't hold the thread for a database call: what's below waits on the reactor, or the blocking pool for connecting. A program without them links none of that,
   and gets libpq's plain calls. */
#ifdef SLOPPY_USES_TASKS
#include <stdatomic.h>
#include <sys/stat.h>
#include "tasks.h"
#endif

/* A statement's first use, and a transaction's `begin`, go in libpq's pipeline mode, with what comes after them in the same round trip. */
#ifndef LIBPQ_HAS_PIPELINING
#error "this libpq is older than PostgreSQL 14's, which is the first with the pipeline mode that SQL here needs"
#endif

#define SL_PG_MAX_PARAMS 256

struct SlPgList;

#ifndef SL_DB_READER
#define SL_DB_READER
/* What a typed stream's `DbStream` holds, which is dropped with it: the connection until the stream ends or the connection closes, which forget it, and which
   stream it reads. A drop can't wait, so it only tells a connection that still has the stream, which ends it without waiting or before its next statement. */
typedef struct SlDbReader {
    void *db;
    int64_t stream;
} SlDbReader;
static void sl_db_reader_forget(SlDbReader **reader) {
    if (*reader) (*reader)->db = NULL;
    *reader = NULL;
}
#endif

typedef struct SlPgDb {
    int engine; /* 'p', first, so sloppy_db.h can tell */
    PGconn *conn;
    uint8_t *prepared;
    int64_t prepared_size;
    char *params[SL_PG_MAX_PARAMS];
    char state[6];
    char *message;
    char *constraint;
    int64_t stream;   /* the number of the stream that has this connection, or 0 */
    int64_t streams;  /* how many there have been, to number the next */
    bool stream_in_transaction;
    bool stream_orphaned; /* what has the connection was dropped before it ended, so the next thing to use it ends it first */
    SlDbReader *reader;   /* the typed stream's, while it's going */
    /* What holds the connection with a statement of its own, as `import std/dynamicsql`'s query does, and what ends it: when the connection is taken back, or
       with `closing` when it's closed, and then the holder lets go of this pointer too. NULL for none, as with a typed stream. */
    void *holder;
    void (*end_holder)(void *holder, bool closing);
    PGresult *batch;  /* the stream's rows being read */
    uint64_t deadline_ns; /* when the next statement is cancelled, from `.timeout(...)`, or 0 */
    bool timed_out;
    bool checking; /* in `sl_pg_check`, whose statement isn't cancelled if it's late or stopped: the connection is given up on instead */
    pid_t pid; /* the process that opened it, the only one that can end it */
    char *notices; /* what the server said, each ended by a 0, for dynamicsql's `keepNotices`. Only a program that asks has these */
    size_t notices_used, notices_read, notices_room;
    struct SlPgList *list;         /* the list of rows being built, see sl_pg_rows_begin */
    int lengths[SL_PG_MAX_PARAMS]; /* a binary parameter's length */
    int formats[SL_PG_MAX_PARAMS]; /* 1 for a binary one, which only a list of rows sends, until its statement is over */
    FILE *trace; /* where `SLOPPY_PG_TRACE` has libpq write what's said on the connection, or NULL */
    /* What's sent ahead of the next statement, in the same round trip: a transaction's `begin` and `set local`s, and savepoints and their releases. Each ends with
       a 0. See sl_pg_begin. */
    char *pending;
    size_t pending_used, pending_room;
    bool begin_pending; /* the transaction's `begin` is in `pending`, so the server doesn't know of it yet */
    bool pipelined;     /* the stream's statement went in pipeline mode, behind what was pending, which is left once it ends */
} SlPgDb;

typedef struct SlPgRows {
    PGresult *result;
} SlPgRows;

/* One per program, like sloppy_db.h's: the code asking why a connection failed may be in another C file than the code that connected. */
__attribute__((weak)) _Thread_local char *sl_pg_connect_failure;
__attribute__((weak)) _Thread_local bool sl_pg_connect_refused; // the last connect's failure was what it was given, before anything was sent

/* An OAuth bearer token given to `Db.connect`, for PostgreSQL 18's OAUTHBEARER. libpq asks for one through a process-wide hook, so each
   connection's token is kept by its PGconn until its handshake ends, and the hook hands libpq a copy, wiped when libpq lets it go. A
   connection given no token gets what libpq would have done anyway. The hook is installed the first time a token is given, so a program
   that never gives one runs libpq unchanged. An older libpq has no hook, and giving it a token fails the connect. */
#ifdef LIBPQ_HAS_PROMPT_OAUTH_DEVICE
#include <pthread.h>
typedef struct SlPgToken {
    PGconn *conn;
    char *token;
    struct SlPgToken *next;
} SlPgToken;
__attribute__((weak)) pthread_mutex_t sl_pg_tokens_lock = PTHREAD_MUTEX_INITIALIZER;
__attribute__((weak)) pthread_once_t sl_pg_hook_once = PTHREAD_ONCE_INIT;
__attribute__((weak)) SlPgToken *sl_pg_tokens;
__attribute__((weak)) PQauthDataHook_type sl_pg_next_hook;

static void sl_pg_wipe(char *text) {
    if (!text) return;
    volatile char *p = text;
    while (*p) *p++ = 0;
    free(text);
}

static void sl_pg_token_cleanup(PGconn *conn, PGoauthBearerRequest *request) {
    (void)conn;
    sl_pg_wipe(request->token);
    request->token = NULL;
}

static int sl_pg_auth_hook(PGauthData type, PGconn *conn, void *data) {
    if (type == PQAUTHDATA_OAUTH_BEARER_TOKEN) {
        char *found = NULL;
        pthread_mutex_lock(&sl_pg_tokens_lock);
        for (SlPgToken *t = sl_pg_tokens; t && !found; t = t->next) {
            if (t->conn == conn) found = strdup(t->token);
        }
        pthread_mutex_unlock(&sl_pg_tokens_lock);
        if (found) {
            PGoauthBearerRequest *request = data;
            request->token = found;
            request->cleanup = sl_pg_token_cleanup;
            return 1;
        }
    }
    return sl_pg_next_hook(type, conn, data);
}

static void sl_pg_install_hook(void) {
    sl_pg_next_hook = PQgetAuthDataHook();
    PQsetAuthDataHook(sl_pg_auth_hook);
}

/* Keeps `token` for `conn`'s handshake. False when there's nothing to connect with. */
static bool sl_pg_token_for(PGconn *conn, const char *token) {
    if (!token || !*token) return true;
    pthread_once(&sl_pg_hook_once, sl_pg_install_hook);
    SlPgToken *kept = malloc(sizeof *kept);
    char *copy = strdup(token);
    if (!kept || !copy) abort();
    kept->conn = conn;
    kept->token = copy;
    pthread_mutex_lock(&sl_pg_tokens_lock);
    kept->next = sl_pg_tokens;
    sl_pg_tokens = kept;
    pthread_mutex_unlock(&sl_pg_tokens_lock);
    return true;
}

static void sl_pg_token_done(PGconn *conn) {
    pthread_mutex_lock(&sl_pg_tokens_lock);
    for (SlPgToken **at = &sl_pg_tokens; *at; at = &(*at)->next) {
        if ((*at)->conn != conn) continue;
        SlPgToken *gone = *at;
        *at = gone->next;
        sl_pg_wipe(gone->token);
        free(gone);
        break;
    }
    pthread_mutex_unlock(&sl_pg_tokens_lock);
}
#else
static bool sl_pg_token_for(PGconn *conn, const char *token) {
    (void)conn;
    if (!token || !*token) return true;
    free(sl_pg_connect_failure);
    sl_pg_connect_failure = strdup("this libpq is older than PostgreSQL 18's, which is the first that can sign in with OAuth");
    return false;
}
static void sl_pg_token_done(PGconn *conn) { (void)conn; }
#endif

static void sl_pg_note(SlPgDb *db, const char *state, const char *message, const char *constraint) {
    snprintf(db->state, sizeof db->state, "%s", state ? state : "");
    free(db->message);
    free(db->constraint);
    db->message = strdup(message ? message : "");
    db->constraint = strdup(constraint ? constraint : "");
}

static void sl_pg_note_result(SlPgDb *db, PGresult *res) {
    const char *message = PQresultErrorField(res, PG_DIAG_MESSAGE_PRIMARY);
    /* As far as anyone needs to know, a cancel sent for a deadline is the server's statement timeout, and it's reported as the server would report one. */
    const char *state = PQresultErrorField(res, PG_DIAG_SQLSTATE);
    if (db->timed_out && state && strcmp(state, "57014") == 0) message = "canceling statement due to statement timeout";
    /* A server that didn't answer its cancels in time has had its connection given up on, and that's still the statement's timeout. */
    if (db->timed_out && !state && PQstatus(db->conn) == CONNECTION_BAD) {
        sl_pg_note(db, "57014", "canceling statement due to statement timeout, which the server didn't answer, so the connection was closed", NULL);
        return;
    }
    sl_pg_note(db, PQresultErrorField(res, PG_DIAG_SQLSTATE), message ? message : PQerrorMessage(db->conn), PQresultErrorField(res, PG_DIAG_CONSTRAINT_NAME));
}

/* A library shouldn't write to the program's stderr. */
static void sl_pg_ignore_notice(void *context, const char *message) {}

/* Out of libpq's pipeline mode, which only fails if the round trip wasn't read to its end, as when the connection's gone. One that's still there then can't be
   trusted to be where it seems, so it's given up on. */
static void sl_pg_unpipeline(SlPgDb *db) {
    if (!PQexitPipelineMode(db->conn)) shutdown(PQsocket(db->conn), SHUT_RDWR);
}

static void sl_pg_defer(SlPgDb *db, const char *text) {
    const size_t size = strlen(text) + 1;
    if (db->pending_used + size > db->pending_room) {
        db->pending_room = db->pending_room * 2 + size + 64;
        db->pending = realloc(db->pending, db->pending_room);
        if (!db->pending) abort();
    }
    memcpy(db->pending + db->pending_used, text, size);
    db->pending_used += size;
}

static void sl_pg_forget_pending(SlPgDb *db) {
    db->pending_used = 0;
    db->begin_pending = false;
}

/* Takes `text` off the end of what's pending, if it's there. */
static bool sl_pg_unpend(SlPgDb *db, const char *text) {
    const size_t size = strlen(text) + 1, used = db->pending_used;
    if (used < size || memcmp(db->pending + used - size, text, size) != 0 || (used > size && db->pending[used - size - 1] != 0)) return false;
    db->pending_used -= size;
    return true;
}

static int sl_pg_pending_count(SlPgDb *db) {
    int count = 0;
    for (size_t at = 0; at < db->pending_used; at += strlen(db->pending + at) + 1) count++;
    return count;
}

/* What's pending, each as a statement of its own in the pipeline, and then it's no longer pending. */
static bool sl_pg_send_pending(SlPgDb *db) {
    bool sent = true;
    for (size_t at = 0; at < db->pending_used && sent; at += strlen(db->pending + at) + 1) {
        sent = PQsendQueryParams(db->conn, db->pending + at, 0, NULL, NULL, NULL, NULL, 0);
    }
    sl_pg_forget_pending(db);
    return sent;
}

/* How long a connection has to be made when the URL doesn't say, in seconds, as `connect_timeout`: a server that's gone, or that takes the connection and never
   answers, would otherwise hold whoever's connecting for minutes or for good. */
#define SL_PG_CONNECT_TIMEOUT "10"

/* The URL's `connect_timeout`, or the default, in ns. 0 is none, and less than 2 s is 2, as libpq has it. */
static uint64_t sl_pg_connect_timeout_ns(PGconn *conn) {
    long seconds = 0;
    PQconninfoOption *info = PQconninfo(conn);
    for (PQconninfoOption *o = info; o && o->keyword; o++) {
        if (strcmp(o->keyword, "connect_timeout") == 0 && o->val) seconds = strtol(o->val, NULL, 10);
    }
    PQconninfoFree(info);
    if (seconds <= 0) return 0;
    return (uint64_t)(seconds < 2 ? 2 : seconds) * 1000000000ull;
}

/* A socket whose handshake has run past `connect_timeout`, which libpq only keeps to in its own blocking connect, where it's driven here. It's shut down, which
   libpq takes as it takes a server that refused while connecting, and goes on to the URL's next address or host, if there is one, and otherwise as the server
   having gone. False if this one has been shut down already and still isn't over a second later, to stop waiting on it. */
static bool sl_pg_late(int fd, bool *shut, uint64_t *deadline, uint64_t now) {
    if (*shut) return false;
    shutdown(fd, SHUT_RDWR);
    *shut = true;
    *deadline = now + 1000000000ull;
    return true;
}

static PGresult *sl_pg_gather(SlPgDb *db, int sent, int statements);

#ifdef SLOPPY_USES_TASKS

/* How long the server gets to answer a cancel before the connection is given up on, as one that's gone quiet can take for ever. */
#define SL_PG_CANCEL_GRACE_NS 5000000000ull
/* How long it waits on the socket before looking again. TLS can hold data already read, which the socket says nothing about. */
#define SL_PG_LOOK_AGAIN_NS 100000000ull
/* How long a result that's arriving without a pause is read before the other tasks get a turn. */
#define SL_PG_SLICE_NS 1000000ull

typedef struct SlPgCancel {
    PGcancel *cancel;
    _Atomic int state; /* 1 once it's been sent, and 2 once nobody's waiting to hear that, so whichever comes second frees this */
} SlPgCancel;

/* How long after a cancel the next is sent, if the statement hasn't answered, doubling each time up to 16 times this. The server only acts on a cancel while it's
   running a statement: one that comes while it's still reading the statement, as a large list of rows takes a while to read, is dropped. */
#define SL_PG_CANCEL_AGAIN_NS 10000000ull

typedef struct SlPgWait {
    bool cancelling;
    SlDefer held; /* what being cancelled goes back to, once the statement has been taken care of */
    SlPgCancel *sending; /* the cancel last sent, which at most one is at a time */
    uint64_t give_up;
    uint64_t again; /* when another cancel is sent, if the statement still hasn't answered */
    int sent;       /* how many have been */
    int fd;
} SlPgWait;

/* PQcancel opens a connection of its own and waits for it, and it's safe on any thread. It returns once the server has closed that connection, which it does after
   it has signalled the statement's process, so from then on the cancel can't land on a later statement. */
static void sl_pg_send_cancel(void *arg) {
    SlPgCancel *sending = arg;
    char why[256];
    PQcancel(sending->cancel, why, sizeof why);
    PQfreeCancel(sending->cancel);
    if (atomic_exchange(&sending->state, 1) == 2) free(sending);
}

/* Whether the cancel last sent has got there, and lets go of it if it has. */
static bool sl_pg_cancel_arrived(SlPgWait *wait) {
    if (!wait->sending) return true;
    if (atomic_load(&wait->sending->state) == 0) return false;
    if (atomic_exchange(&wait->sending->state, 2) == 1) free(wait->sending);
    wait->sending = NULL;
    return true;
}

/* Sends a cancel, unless the last one is still on its way. */
static void sl_pg_cancel_again(SlPgDb *db, SlPgWait *wait) {
    const uint64_t now = sl_now_ns();
    if (!sl_pg_cancel_arrived(wait)) {
        wait->again = now + 1000000ull;
        return;
    }
    wait->again = now + (SL_PG_CANCEL_AGAIN_NS << (wait->sent < 4 ? wait->sent : 4));
    wait->sent++;
    PGcancel *cancel = PQgetCancel(db->conn);
    if (!cancel) return;
    wait->sending = calloc(1, sizeof *wait->sending);
    if (!wait->sending) abort();
    wait->sending->cancel = cancel;
    sl_blocking_detached(sl_pg_send_cancel, wait->sending);
}

/* The task carries on as if it were in a `defer` until the server has said what became of the statement, so that the connection stays usable. `sl_pg_ready` sends the
   cancel again until the statement answers, and `sl_pg_wait_end` puts things back. */
static void sl_pg_begin_cancel(SlPgDb *db, SlPgWait *wait) {
    if (wait->cancelling) return;
    wait->cancelling = true;
    wait->held = sl_defer_begin();
    wait->give_up = sl_now_ns() + SL_PG_CANCEL_GRACE_NS;
    wait->fd = PQsocket(db->conn);
    /* A check's connection isn't kept once it's late, so there's nothing to keep usable, and a server that's gone quiet isn't waited on to hear a cancel. */
    if (db->checking) {
        shutdown(wait->fd, SHUT_RDWR);
        return;
    }
    sl_pg_cancel_again(db, wait);
}

/* A statement can finish while a cancel is on its way, which would then hit the next statement, so the next isn't sent until it has arrived, when the server
   ignores it, as nothing's running. One that hasn't arrived in the grace period never will, and rather than risk it, the connection is given up on. */
static void sl_pg_wait_end(SlPgWait *wait) {
    if (!wait->cancelling) return;
    wait->cancelling = false;
    while (!sl_pg_cancel_arrived(wait) && sl_now_ns() < wait->give_up) sl_sleep_ms(1);
    if (wait->sending) {
        if (atomic_exchange(&wait->sending->state, 2) == 1) {
            free(wait->sending);
        } else {
            shutdown(wait->fd, SHUT_RDWR);
        }
        wait->sending = NULL;
    }
    sl_defer_end(wait->held);
}

/* What a deadline or a cancel needs now. A deadline that's passed is a cancel once the whole statement has been sent, since the server would drop one before then,
   and a cancel is sent again until the statement answers. False once the server has had its grace period, after which the connection is given up on. `next` is
   the latest it needs to be asked again. */
static bool sl_pg_keep_time(SlPgDb *db, SlPgWait *wait, bool sending, uint64_t now, uint64_t *next) {
    if (db->deadline_ns && !wait->cancelling && now >= db->deadline_ns) {
        db->timed_out = true;
        if (!sending) {
            sl_pg_begin_cancel(db, wait);
        } else if (now - db->deadline_ns > SL_PG_CANCEL_GRACE_NS) {
            return false;
        }
    }
    if (wait->cancelling) {
        if (now > wait->give_up) return false;
        if (!sending && !db->checking) {
            if (now >= wait->again) sl_pg_cancel_again(db, wait);
            if (wait->again < *next) *next = wait->again;
        }
        if (wait->give_up < *next) *next = wait->give_up;
    } else if (db->deadline_ns && db->deadline_ns > now && db->deadline_ns < *next) {
        *next = db->deadline_ns;
    }
    return true;
}

/* Waits until libpq has a result or the end of them, sending what it has yet to send. False if the connection's gone; PQgetResult then says why. The reactor only
   says when something changes, and PQconsumeInput may not have read everything, so it asks once more before waiting.

   It reads only when there's something to read. A statement that's just been sent has no answer yet, and the end of its results is usually in what was read with
   them, so reading first each time was two reads that found nothing for every one that did. Over TLS it reads each time, as it did: OpenSSL can hold what it has
   read from the socket and libpq hasn't taken yet, which the socket says nothing about, so the reactor would never wake for it. A wait that runs out reads too. */
static bool sl_pg_ready(SlPgDb *db, SlPgWait *wait) {
    PGconn *conn = db->conn;
    const int fd = PQsocket(conn);
    const bool tls = PQsslInUse(conn);
    uint64_t reading_since = 0;
    bool readable = false;
    for (;;) {
        const int unsent = PQflush(conn);
        if (unsent < 0) return false;
        if (unsent == 0 && !PQisBusy(conn)) return true;
        if (readable || tls) {
            readable = false;
            if (!PQconsumeInput(conn)) return false;
            if (unsent == 0 && !PQisBusy(conn)) return true;
        }
        /* Looked at on every turn, as one that's still sending may never find the socket idle. */
        uint64_t wake = UINT64_MAX;
        if ((db->deadline_ns || wait->cancelling) && !sl_pg_keep_time(db, wait, unsent != 0, sl_now_ns(), &wake)) {
            shutdown(fd, SHUT_RDWR);
            return false;
        }
        struct pollfd there = {.fd = fd, .events = (short)(unsent ? POLLIN | POLLOUT : POLLIN)};
        if (poll(&there, 1, 0) > 0) {
            /* Anything but room to write is something to read, or the connection ending, which reading finds out. */
            readable = (there.revents & ~POLLOUT) != 0;
            /* A server that's sending many rows flat out never leaves the socket empty, so the other tasks get a turn for each millisecond of it. */
            const uint64_t now = sl_now_ns();
            if (!reading_since) reading_since = now;
            if (now - reading_since < SL_PG_SLICE_NS) continue;
            reading_since = 0;
            sl_yield();
            if (sl_unwinding) sl_pg_begin_cancel(db, wait);
            continue;
        }
        reading_since = 0;
        const uint64_t now = sl_now_ns();
        if (now + SL_PG_LOOK_AGAIN_NS < wake) wake = now + SL_PG_LOOK_AGAIN_NS;
        const SlFdWait waited = sl_fd_wait(fd, unsent != 0, wake);
        if (waited == SL_FD_CANCELLED) sl_pg_begin_cancel(db, wait);
        /* Woken for the socket while only waiting to read: there's something there, and no need to ask. Once the wait has run out, it's read anyway. */
        readable = waited != SL_FD_CANCELLED && unsent == 0;
    }
}

/* Waits until more of a COPY's rows can be read. As with `sl_pg_ready`, the reactor only says when something changes and PQconsumeInput
   may not have read everything, so it looks first. Otherwise a server that has stopped writing until this side reads would only be read
   each time the wait runs out (SL_PG_LOOK_AGAIN_NS), a buffer at a time. */
static SlFdWait sl_pg_copy_wait(PGconn *conn) {
    struct pollfd there = {.fd = PQsocket(conn), .events = POLLIN};
    if (poll(&there, 1, 0) > 0) return SL_FD_READY;
    return sl_fd_wait(PQsocket(conn), false, sl_now_ns() + SL_PG_LOOK_AGAIN_NS);
}

/* Nothing here has anywhere to put COPY's rows: they're read and dropped. One that wants to be sent some is told there's none. */
static void sl_pg_past_copy(SlPgDb *db, SlPgWait *wait) {
    for (;;) {
        char *row = NULL;
        const int got = PQgetCopyData(db->conn, &row, 1);
        if (row) PQfreemem(row);
        if (got < 0) return;
        if (got > 0) continue;
        if (sl_pg_copy_wait(db->conn) == SL_FD_CANCELLED) sl_pg_begin_cancel(db, wait);
        if (!PQconsumeInput(db->conn)) return;
    }
}

static PGresult *sl_pg_collect(SlPgDb *db, int sent) { return sl_pg_gather(db, sent, 0); }

static PGresult *sl_pg_send_text(SlPgDb *db, const char *text) { return sl_pg_collect(db, PQsendQuery(db->conn, text)); }
static PGresult *sl_pg_send_params(SlPgDb *db, const char *text, int count, const char *const *params) { return sl_pg_collect(db, PQsendQueryParams(db->conn, text, count, NULL, params, NULL, NULL, 0)); }
static PGresult *sl_pg_exec_prepared(SlPgDb *db, const char *name, int count, const char *const *params, const int *lengths, const int *formats) { return sl_pg_collect(db, PQsendQueryPrepared(db->conn, name, count, params, lengths, formats, 0)); }

typedef struct SlPgStart {
    const char *const *keys, *const *values;
    PGconn *conn;
} SlPgStart;

static void sl_pg_start(void *arg) {
    SlPgStart *start = arg;
    start->conn = PQconnectStartParams(start->keys, start->values, 1);
}

/* The handshake is libpq's non-blocking one, on the reactor, so a connection never holds the thread. Name lookup is the system's and can wait,
   and libpq does it as it starts, so starting goes to the blocking pool, as `net`'s lookups do. A second host in the URL is only looked up if
   the first fails, and that's done here. libpq can move to another socket on the way, as OAuth's discovery does when it connects again, so
   the socket to wait on is asked for each time, and told apart by its inode, since a new socket can have the old one's number. Each socket
   has `connect_timeout`, as `sl_pg_late` says. */
static PGconn *sl_pg_open_conn(const char *const *keys, const char *const *values, const char *oauth_token, bool *timed_out) {
    SlPgStart start = {keys, values, NULL};
    sl_blocking_fs(sl_pg_start, &start);
    PGconn *conn = start.conn;
    if (!conn) return NULL;
    if (!sl_pg_token_for(conn, oauth_token)) {
        PQfinish(conn);
        return NULL;
    }
    const uint64_t limit = sl_pg_connect_timeout_ns(conn);
    uint64_t deadline = 0;
    bool shut = false;
    int fd = -1;
    ino_t ino = 0;
    PostgresPollingStatusType status = PQsocket(conn) < 0 ? PGRES_POLLING_FAILED : PGRES_POLLING_WRITING;
    while (status != PGRES_POLLING_OK && status != PGRES_POLLING_FAILED) {
        const int now = PQsocket(conn);
        struct stat seen;
        if (now < 0 || fstat(now, &seen) != 0) break;
        if (now != fd || seen.st_ino != ino) {
            if (fd >= 0) sl_fd_forget(fd);
            fd = now;
            ino = seen.st_ino;
            sl_fd_register(fd);
            deadline = limit ? sl_now_ns() + limit : 0;
            shut = false;
        }
        /* The reactor is edge-triggered, and libpq can ask to write twice in a row, as the connect completes and then to send the startup
           packet, with the socket writable all along. So what's ready now isn't waited for. */
        const bool writing = status == PGRES_POLLING_WRITING;
        struct pollfd there = {.fd = fd, .events = writing ? POLLOUT : POLLIN};
        const bool ready = poll(&there, 1, 0) > 0 && (there.revents & (there.events | POLLERR | POLLHUP));
        if (!ready) {
            const SlFdWait waited = sl_fd_wait(fd, writing, deadline);
            if (waited == SL_FD_CANCELLED) break;
            if (waited == SL_FD_TIMEOUT && deadline && sl_now_ns() >= deadline) {
                *timed_out = true;
                if (!sl_pg_late(fd, &shut, &deadline, sl_now_ns())) break;
            }
        }
        status = PQconnectPoll(conn);
    }
    sl_pg_token_done(conn);
    const int last = PQsocket(conn);
    struct stat seen;
    if (last >= 0 && (last != fd || (fstat(last, &seen) == 0 && seen.st_ino != ino))) {
        if (fd >= 0) sl_fd_forget(fd);
        sl_fd_register(last);
    }
    return conn;
}

/* On the reactor from here on, and nothing it does waits for a full socket. The handshake above has already registered it. */
static void sl_pg_opened(PGconn *conn) { PQsetnonblocking(conn, 1); }

static void sl_pg_closing(PGconn *conn) {
    const int fd = PQsocket(conn);
    if (fd >= 0) sl_fd_forget(fd);
}

#else

static uint64_t sl_now_ns(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (uint64_t)now.tv_sec * 1000000000ull + (uint64_t)now.tv_nsec;
}

/* Without tasks, PQgetResult waits by itself, and a cancel is sent and waited for there and then. Sending a statement waits until it's all gone, so a cancel always
   comes after that, but the server may still be reading it, and drops a cancel then. So it's sent again, as with tasks, until the statement answers. */
#define SL_PG_CANCEL_GRACE_NS 5000000000ull
#define SL_PG_CANCEL_AGAIN_NS 10000000ull
typedef struct SlPgWait {
    bool cancelling;
    uint64_t give_up, again;
    int sent;
} SlPgWait;
static void sl_pg_begin_cancel(SlPgDb *db, SlPgWait *wait);
static void sl_pg_cancel_again(SlPgDb *db, SlPgWait *wait);

/* Only a deadline needs watching the socket: without one, PQgetResult can wait however long it takes. */
static bool sl_pg_ready(SlPgDb *db, SlPgWait *wait) {
    if (!db->deadline_ns) return true;
    for (;;) {
        if (!PQconsumeInput(db->conn)) return false;
        if (!PQisBusy(db->conn)) return true;
        const uint64_t now = sl_now_ns();
        if (!wait->cancelling && now >= db->deadline_ns) {
            db->timed_out = true;
            sl_pg_begin_cancel(db, wait);
            continue;
        }
        uint64_t wake = db->deadline_ns;
        if (wait->cancelling) {
            if (now > wait->give_up) {
                shutdown(PQsocket(db->conn), SHUT_RDWR);
                return false;
            }
            if (!db->checking && now >= wait->again) sl_pg_cancel_again(db, wait);
            wake = db->checking || wait->give_up < wait->again ? wait->give_up : wait->again;
        }
        struct pollfd there = {.fd = PQsocket(db->conn), .events = POLLIN};
        (void)poll(&there, 1, wake > now ? (int)((wake - now + 999999) / 1000000) : 0);
    }
}

/* Without tasks the connection blocks, so a COPY's rows are read as they come. */
static void sl_pg_past_copy(SlPgDb *db, SlPgWait *wait) {
    (void)wait;
    for (;;) {
        char *row = NULL;
        const int got = PQgetCopyData(db->conn, &row, 0);
        if (row) PQfreemem(row);
        if (got < 0) return;
    }
}

static PGresult *sl_pg_collect(SlPgDb *db, int sent) { return sl_pg_gather(db, sent, 0); }

/* Not PQexec, which leaves a COPY going for its caller, and nothing here has rows to send one. */
static PGresult *sl_pg_send_text(SlPgDb *db, const char *text) { return sl_pg_collect(db, PQsendQuery(db->conn, text)); }
static PGresult *sl_pg_send_params(SlPgDb *db, const char *text, int count, const char *const *params) { return PQexecParams(db->conn, text, count, NULL, params, NULL, NULL, 0); }
static PGresult *sl_pg_exec_prepared(SlPgDb *db, const char *name, int count, const char *const *params, const int *lengths, const int *formats) {
    if (!db->deadline_ns) return PQexecPrepared(db->conn, name, count, params, lengths, formats, 0);
    return sl_pg_collect(db, PQsendQueryPrepared(db->conn, name, count, params, lengths, formats, 0));
}

/* Without a token it's libpq's blocking connect, which keeps to `connect_timeout` itself. A token has to be kept for its PGconn before the handshake, so that's
   libpq's non-blocking one, waited on with poll, with `connect_timeout` for each socket as with tasks. */
static PGconn *sl_pg_open_conn(const char *const *keys, const char *const *values, const char *oauth_token, bool *timed_out) {
    if (!oauth_token || !*oauth_token) return PQconnectdbParams(keys, values, 1);
    PGconn *conn = PQconnectStartParams(keys, values, 1);
    if (!conn) return NULL;
    if (!sl_pg_token_for(conn, oauth_token)) {
        PQfinish(conn);
        return NULL;
    }
    const uint64_t limit = sl_pg_connect_timeout_ns(conn);
    uint64_t deadline = 0;
    bool shut = false;
    int fd = -1;
    PostgresPollingStatusType status = PGRES_POLLING_WRITING;
    while (status != PGRES_POLLING_OK && status != PGRES_POLLING_FAILED && PQsocket(conn) >= 0) {
        if (PQsocket(conn) != fd) {
            fd = PQsocket(conn);
            deadline = limit ? sl_now_ns() + limit : 0;
            shut = false;
        }
        struct pollfd there = {.fd = fd, .events = status == PGRES_POLLING_WRITING ? POLLOUT : POLLIN};
        const uint64_t now = sl_now_ns(), ms = deadline > now ? (deadline - now + 999999) / 1000000 : 0;
        if (poll(&there, 1, !deadline ? -1 : ms > INT32_MAX ? INT32_MAX : (int)ms) == 0 && deadline && sl_now_ns() >= deadline) {
            *timed_out = true;
            if (!sl_pg_late(fd, &shut, &deadline, sl_now_ns())) break;
        }
        status = PQconnectPoll(conn);
    }
    sl_pg_token_done(conn);
    return conn;
}
static void sl_pg_opened(PGconn *conn) { (void)conn; }
static void sl_pg_closing(PGconn *conn) { (void)conn; }

/* PQcancel returns once the server has signalled the statement's process, so no cancel is ever left on its way to land on a later statement. */
static void sl_pg_cancel_again(SlPgDb *db, SlPgWait *wait) {
    wait->again = sl_now_ns() + (SL_PG_CANCEL_AGAIN_NS << (wait->sent < 4 ? wait->sent : 4));
    wait->sent++;
    PGcancel *cancel = PQgetCancel(db->conn);
    if (!cancel) return;
    char why[256];
    PQcancel(cancel, why, sizeof why);
    PQfreeCancel(cancel);
}

static void sl_pg_begin_cancel(SlPgDb *db, SlPgWait *wait) {
    if (wait->cancelling) return;
    wait->cancelling = true;
    wait->give_up = sl_now_ns() + SL_PG_CANCEL_GRACE_NS;
    if (db->checking) {
        shutdown(PQsocket(db->conn), SHUT_RDWR);
        return;
    }
    sl_pg_cancel_again(db, wait);
}
static void sl_pg_wait_end(SlPgWait *wait) { wait->cancelling = false; }

#endif

/* What PQexec gives, from what a PQsend... started, watching for a deadline: the first failure, or the last result. A COPY's rows are read and dropped, and one
   that wants rows is told there are none, with or without tasks: only the wait differs. In pipeline mode, `statements` says how far: -1 is to the end of the
   round trip, which leaves the pipeline, and a count is to the end of that many statements' results, unless one fails, when it's to the end of the round trip too. */
static PGresult *sl_pg_gather(SlPgDb *db, int sent, int statements) {
    PGresult *kept = NULL;
    const bool pipelined = statements != 0;
    bool ended = false;   /* the last was the end of a statement's results, which in a pipeline the next statement's follow */
    bool stopped = false; /* at the end of the statements asked for, with the rest of the round trip still to come */
    if (sent) {
        SlPgWait wait = {0};
        for (;;) {
            (void)sl_pg_ready(db, &wait);
            PGresult *res = PQgetResult(db->conn);
            if (!res) {
                if (!pipelined || ended || PQstatus(db->conn) == CONNECTION_BAD) break;
                ended = true;
                if (statements > 0 && --statements == 0 && kept && PQresultStatus(kept) != PGRES_FATAL_ERROR) {
                    stopped = true;
                    break;
                }
                continue;
            }
            ended = false;
            const ExecStatusType status = PQresultStatus(res);
            if (status == PGRES_PIPELINE_SYNC) {
                PQclear(res);
                break;
            }
            if (status == PGRES_PIPELINE_ABORTED) {
                PQclear(res);
                continue;
            }
            if (status == PGRES_COPY_OUT || status == PGRES_COPY_BOTH) {
                PQclear(res);
                sl_pg_past_copy(db, &wait);
                continue;
            }
            if (kept && PQresultStatus(kept) == PGRES_FATAL_ERROR) {
                PQclear(res);
            } else {
                PQclear(kept);
                kept = res;
            }
            if (status == PGRES_COPY_IN) PQputCopyEnd(db->conn, "there's nothing here to send a COPY's data");
            if (PQstatus(db->conn) == CONNECTION_BAD) break;
        }
        sl_pg_wait_end(&wait);
    }
    if (pipelined && !stopped) sl_pg_unpipeline(db);
    /* A connection that's gone doesn't always have a result to say so, and the last good one mustn't be taken for the answer. */
    if (!kept || (PQstatus(db->conn) == CONNECTION_BAD && PQresultStatus(kept) != PGRES_FATAL_ERROR)) {
        PQclear(kept);
        kept = PQmakeEmptyPGresult(db->conn, PGRES_FATAL_ERROR);
    }
    return kept;
}

/* Whether the session's zone is a zone's name, of letters, digits, `/`, `_`, `+` and `-`, so it's one `-c` option and nothing more. */
static bool sl_pg_time_zone_fits(const char *zone) {
    const size_t n = strlen(zone);
    return n > 0 && n <= 64 && strspn(zone, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/_+-") == n;
}

/* The timeouts, in ms or 0 for none, go as `-c` options after any the URL has. A `zone` that isn't "" goes as `-c TimeZone=` before them, so a
   `TimeZone` the URL sets is the one the session has. An empty `application_name` is left to the URL. An OAuth token, or "" for none, is given to libpq
   when the server asks for one. */
static SlPgDb *sl_pg_connect(const char *url, int64_t statement_ms, int64_t lock_ms, int64_t idle_ms, const char *application_name, const char *oauth_token, const char *zone) {
    char *merged = NULL;
    sl_pg_connect_refused = false;
    if (*zone && !sl_pg_time_zone_fits(zone)) {
        free(sl_pg_connect_failure);
        sl_pg_connect_failure = strdup("`timeZone` has to be a zone's name, of letters, digits, `/`, `_`, `+` and `-`");
        sl_pg_connect_refused = true;
        return NULL;
    }
    if (statement_ms || lock_ms || idle_ms || *zone) {
        const char *before = "";
        PQconninfoOption *parsed = PQconninfoParse(url, NULL);
        for (PQconninfoOption *o = parsed; o && o->keyword; o++) {
            if (strcmp(o->keyword, "options") == 0 && o->val) before = o->val;
        }
        const size_t room = strlen(before) + strlen(zone) + 220;
        merged = malloc(room);
        int n = *zone ? snprintf(merged, room, "-c TimeZone=%s %s", zone, before) : snprintf(merged, room, "%s", before);
        if (statement_ms) n += snprintf(merged + n, room - (size_t)n, " -c statement_timeout=%lld", (long long)statement_ms);
        if (lock_ms) n += snprintf(merged + n, room - (size_t)n, " -c lock_timeout=%lld", (long long)lock_ms);
        if (idle_ms) n += snprintf(merged + n, room - (size_t)n, " -c idle_in_transaction_session_timeout=%lld", (long long)idle_ms);
        PQconninfoFree(parsed);
    }
    /* What comes before `dbname` is a default the URL can change, and what comes after it is kept. Strings here are UTF-8, so the server's text is too. */
    const char *keys[] = {"connect_timeout", "dbname", "client_encoding", "options", "application_name", NULL};
    const char *values[] = {SL_PG_CONNECT_TIMEOUT, url, "UTF8", merged ? merged : "", application_name, NULL};
    free(sl_pg_connect_failure);
    sl_pg_connect_failure = NULL;
    bool timed_out = false;
    PGconn *conn = sl_pg_open_conn(keys, values, oauth_token, &timed_out);
    free(merged);
    if (!conn) {
        if (!sl_pg_connect_failure) sl_pg_connect_failure = strdup("out of memory");
        return NULL;
    }
    if (PQstatus(conn) != CONNECTION_OK) {
        free(sl_pg_connect_failure);
        if (timed_out) {
            const char *said = PQerrorMessage(conn);
            const size_t room = strlen(said) + 160;
            sl_pg_connect_failure = malloc(room);
            if (!sl_pg_connect_failure) abort();
            snprintf(sl_pg_connect_failure, room, "timeout expired: not connected within %llu s, which is the URL's `connect_timeout`, or " SL_PG_CONNECT_TIMEOUT " if it has none: %s",
                     (unsigned long long)(sl_pg_connect_timeout_ns(conn) / 1000000000ull), said);
        } else {
            sl_pg_connect_failure = strdup(PQerrorMessage(conn));
        }
        sl_pg_closing(conn);
        PQfinish(conn);
        return NULL;
    }
    PQsetNoticeProcessor(conn, sl_pg_ignore_notice, NULL);
    sl_pg_opened(conn);
    SlPgDb *db = calloc(1, sizeof(SlPgDb));
    db->engine = 'p';
    db->conn = conn;
    db->pid = getpid();
    /* With `SLOPPY_PG_TRACE=file`, every message on the connection is added to `file` as PQtrace writes it, a line each, which is how tests/sql/trips.slop counts round
       trips. */
    const char *trace = getenv("SLOPPY_PG_TRACE");
    if (trace && *trace && (db->trace = fopen(trace, "a"))) {
        setvbuf(db->trace, NULL, _IOLBF, 0);
        PQtrace(conn, db->trace);
#ifdef PQTRACE_SUPPRESS_TIMESTAMPS
        PQsetTraceFlags(conn, PQTRACE_SUPPRESS_TIMESTAMPS);
#endif
    }
    return db;
}

static const char *sl_pg_connect_error(void) { return sl_pg_connect_failure ? sl_pg_connect_failure : ""; }
/* `22023` for what was refused before anything was sent, as a session's zone that isn't a zone's name, and otherwise `08000`. */
static const char *sl_pg_connect_state(void) { return sl_pg_connect_refused ? "22023" : "08000"; }

/* Called by a `Db`'s last release as well as `close`, so it never waits: the server ends a transaction or stream that's still going, rolling back when the
   connection goes. One a forked worker inherited is its parent's, so it's only freed there, as `sl_pg_abandon` says. */
static void sl_pg_close(SlPgDb *db) {
    /* A query still holding it is told, without waiting, and forgets this connection. */
    if (db->holder) db->end_holder(db->holder, true);
    sl_db_reader_forget(&db->reader);
    PQclear(db->batch);
    if (db->conn && db->pid == getpid()) {
        sl_pg_closing(db->conn);
        PQfinish(db->conn);
    }
    if (db->trace) fclose(db->trace);
    for (int i = 0; i < SL_PG_MAX_PARAMS; i++) free(db->params[i]);
    free(db->prepared);
    free(db->message);
    free(db->constraint);
    free(db->notices);
    free(db->pending);
    free(db);
}

static const char *sl_pg_error_state(SlPgDb *db) { return db->state; }
static const char *sl_pg_error_message(SlPgDb *db) { return db->message ? db->message : ""; }
static const char *sl_pg_error_constraint(SlPgDb *db) { return db->constraint ? db->constraint : ""; }

static void sl_pg_param(SlPgDb *db, int64_t index, const char *value) {
    /* The compiler refuses a query with more, so only C that goes around it gets here. */
    if (index < 0 || index >= SL_PG_MAX_PARAMS) sl_panic("SQL", "a query can send at most 256 parameters");
    free(db->params[index]);
    db->params[index] = value ? strdup(value) : NULL;
}

static void sl_pg_stream_close(SlPgDb *db, int64_t stream);

/* A connection has one statement going at a time, and a stream keeps its own going until it's read to the end or closed. One whose reader was dropped
   is ended here first, since ending it meant waiting, which a release can't do. */
static bool sl_pg_streaming(SlPgDb *db) {
    if (db->stream && db->stream_orphaned) sl_pg_stream_close(db, 0);
    if (!db->stream) return false;
    sl_pg_note(db, "SL003", "a stream on this connection hasn't been read to the end or closed, and a connection runs one statement at a time", NULL);
    return true;
}

/* What's pending, then `text` if it isn't NULL, as one text for the simple protocol, where the server runs each statement in turn and stops at the first that
   fails. NULL if nothing's pending. Nothing is, after this. */
static char *sl_pg_joined(SlPgDb *db, const char *text) {
    if (!db->pending_used) return NULL;
    const size_t length = text ? strlen(text) : 0;
    char *joined = malloc(db->pending_used * 2 + length + 1), *out = joined;
    if (!joined) abort();
    for (size_t at = 0; at < db->pending_used; at += strlen(db->pending + at) + 1) out += sprintf(out, "%s%s", out == joined ? "" : "; ", db->pending + at);
    if (text) sprintf(out, "; %s", text);
    sl_pg_forget_pending(db);
    return joined;
}

/* What has no parameters and no rows: a transaction's own words, or a script of several statements. What's pending goes first, in the same text. */
static bool sl_pg_exec(SlPgDb *db, const char *text) {
    if (sl_pg_streaming(db)) return false;
    char *joined = sl_pg_joined(db, text);
    PGresult *res = sl_pg_send_text(db, joined ? joined : text);
    free(joined);
    ExecStatusType status = PQresultStatus(res);
    bool ok = status == PGRES_COMMAND_OK || status == PGRES_TUPLES_OK;
    if (!ok) sl_pg_note_result(db, res);
    PQclear(res);
    return ok;
}

/* Sends what's pending now, on its own, for a statement that can't take it along, as `import std/dynamicsql`'s can't. NULL if it went well, or if there was nothing,
   and otherwise what failed. */
static PGresult *sl_pg_settle(SlPgDb *db) {
    char *joined = sl_pg_joined(db, NULL);
    if (!joined) return NULL;
    PGresult *res = sl_pg_send_text(db, joined);
    free(joined);
    if (PQresultStatus(res) != PGRES_COMMAND_OK) return res;
    PQclear(res);
    return NULL;
}

/* What the server will say of the transaction once it's heard what's pending: one whose `begin` hasn't gone yet is open. */
static PGTransactionStatusType sl_pg_transaction_status(SlPgDb *db) { return db->begin_pending ? PQTRANS_INTRANS : PQtransactionStatus(db->conn); }

static bool sl_pg_in_transaction(SlPgDb *db) { return sl_pg_transaction_status(db) != PQTRANS_IDLE; }

/* A `begin` that's still pending had no statement after it, so there's nothing to commit, and what else is pending is savepoints' releases, which committing does
   anyway. After a statement has failed, `commit` would be a rollback that reports success, so it isn't sent. */
static bool sl_pg_commit(SlPgDb *db) {
    const bool begun = !db->begin_pending;
    sl_pg_forget_pending(db);
    if (!begun) return true;
    if (PQtransactionStatus(db->conn) == PQTRANS_INERROR) {
        sl_pg_note(db, "25P02", "a statement in this transaction failed and the error was dropped, so it can't commit", NULL);
        return false;
    }
    return sl_pg_exec(db, "commit");
}

/* A savepoint waits for the next statement too, unless a failed statement has left the transaction refusing all but a rollback, when it's sent now to be refused,
   as it always was. */
static bool sl_pg_savepoint(SlPgDb *db) {
    if (sl_pg_streaming(db)) return false;
    if (sl_pg_transaction_status(db) == PQTRANS_INERROR) return sl_pg_exec(db, "savepoint sloppy_tx");
    sl_pg_defer(db, "savepoint sloppy_tx");
    return true;
}

/* A savepoint still pending is dropped. Otherwise its release waits for the next statement or the commit, unless the transaction has failed, which the release says
   now. */
static bool sl_pg_release(SlPgDb *db) {
    if (sl_pg_streaming(db)) return false;
    if (sl_pg_unpend(db, "savepoint sloppy_tx")) return true;
    if (sl_pg_transaction_status(db) == PQTRANS_INERROR) return sl_pg_exec(db, "release sloppy_tx");
    sl_pg_defer(db, "release sloppy_tx");
    return true;
}

/* Undoes the transaction, or with `nested` the savepoint it's in, and lets go of it. What hasn't reached the server is dropped instead. Failures are ignored: they mean
   the connection is gone, or there's nothing left to undo. A stream that's still going is cancelled, where closing it inside a transaction would read the rest:
   what it did is undone either way. */
static void sl_pg_rollback(SlPgDb *db, bool nested) {
    if (db->stream && !db->holder) db->stream_in_transaction = false;
    sl_pg_stream_close(db, 0);
    /* A stream outside a transaction looks like one to libpq while it's going, and once it's ended there's nothing to undo. */
    if (!nested && !db->begin_pending && PQtransactionStatus(db->conn) == PQTRANS_IDLE) {
        sl_pg_forget_pending(db);
        return;
    }
    if (nested) {
        if (!sl_pg_unpend(db, "savepoint sloppy_tx")) (void)sl_pg_exec(db, "rollback to sloppy_tx; release sloppy_tx");
        return;
    }
    const bool begun = !db->begin_pending;
    sl_pg_forget_pending(db);
    if (begun) (void)sl_pg_exec(db, "rollback");
}

/* Ends a round trip in pipeline mode, and waits for all of it: the first failure, or the last result. `sent` is whether all of it went. */
static PGresult *sl_pg_trip_end(SlPgDb *db, bool sent) {
    PGresult *res = sl_pg_gather(db, PQpipelineSync(db->conn), -1);
    if (!sent && PQresultStatus(res) != PGRES_FATAL_ERROR) {
        PQclear(res);
        res = PQmakeEmptyPGresult(db->conn, PGRES_FATAL_ERROR);
    }
    return res;
}

/* Prepares `name` from `text` and describes it, in one round trip with what's pending first. `again` drops one of that name first, which closing does whether or not
   there is one. */
static PGresult *sl_pg_prepare_trip(SlPgDb *db, const char *name, const char *text, bool again) {
    if (!PQenterPipelineMode(db->conn)) return sl_pg_collect(db, 0);
    bool sent = sl_pg_send_pending(db);
#ifdef LIBPQ_HAS_CLOSE_PREPARED
    if (again) sent = sent && PQsendClosePrepared(db->conn, name);
#else
    char drop[48];
    snprintf(drop, sizeof drop, "deallocate %s", name);
    if (again) sent = sent && PQsendQueryParams(db->conn, drop, 0, NULL, NULL, NULL, NULL, 0);
#endif
    sent = sent && PQsendPrepare(db->conn, name, text, 0, NULL) && PQsendDescribePrepared(db->conn, name);
    return sl_pg_trip_end(db, sent);
}

/* Runs prepared `name` with the parameters set, behind what's pending in the same round trip, if anything is. */
static PGresult *sl_pg_run_trip(SlPgDb *db, const char *name, int count) {
    const char *const *params = (const char *const *)db->params;
    if (!db->pending_used) return sl_pg_exec_prepared(db, name, count, params, db->lengths, db->formats);
    if (!PQenterPipelineMode(db->conn)) return sl_pg_collect(db, 0);
    const bool sent = sl_pg_send_pending(db) && PQsendQueryPrepared(db->conn, name, count, params, db->lengths, db->formats, 0);
    return sl_pg_trip_end(db, sent);
}

/* Whether the server's columns are the ones the compiler saw, comma-separated. */
static bool sl_pg_columns_match(SlPgDb *db, PGresult *description, const char *expected) {
    int count = PQnfields(description);
    const char *at = expected;
    for (int c = 0; c < count; c++) {
        const char *name = PQfname(description, c);
        size_t length = strlen(name);
        if (strncmp(at, name, length) != 0 || (at[length] != ',' && at[length] != 0)) return false;
        at += length;
        if (*at == ',') at++;
        else if (c + 1 < count) return false;
    }
    return *at == 0 || count == 0;
}

/* Prepares query `id` on this connection the first time it's run, into `name`. It's prepared and described in one round trip, and the statement isn't sent until
   the description is back, so one whose columns aren't the compiler's never runs. False if it couldn't be prepared, and the error fields say why. */
static bool sl_pg_prepared(SlPgDb *db, int64_t id, const char *text, const char *expected_columns, char name[32]) {
    snprintf(name, 32, "sloppy_%lld", (long long)id);
    if (id >= db->prepared_size) {
        int64_t size = id + 16;
        db->prepared = realloc(db->prepared, (size_t)size);
        memset(db->prepared + db->prepared_size, 0, (size_t)(size - db->prepared_size));
        db->prepared_size = size;
    }
    /* 1 is prepared, and 2 is prepared with columns that didn't match, which is prepared again, as the database may have been put right since. */
    if (db->prepared[id] != 1) {
        PGresult *description = sl_pg_prepare_trip(db, name, text, db->prepared[id] == 2);
        if (PQresultStatus(description) != PGRES_COMMAND_OK) {
            sl_pg_note_result(db, description);
            PQclear(description);
            return false;
        }
        const bool matches = sl_pg_columns_match(db, description, expected_columns);
        PQclear(description);
        db->prepared[id] = matches ? 1 : 2;
        if (!matches) {
            char message[512];
            snprintf(message, sizeof message, "the database doesn't match the schema this was compiled against: expected the columns (%s)", expected_columns);
            sl_pg_note(db, "SL001", message, NULL);
            return false;
        }
    }
    return true;
}

/* Whether a statement failed as one does that the server has forgotten, as after `discard all`, or whose plan no longer gives the columns it did, as after
   another session changed a table it reads. */
static bool sl_pg_stale(PGresult *res) {
    const char *state = PQresultErrorField(res, PG_DIAG_SQLSTATE);
    return state && (strcmp(state, "0A000") == 0 || strcmp(state, "26000") == 0);
}

/* NULL on failure, and the error fields say why. A statement that's gone stale is prepared again the next time, which compares its columns again, and outside a
   transaction that's at once. */
static SlPgRows *sl_pg_run_prepared(SlPgDb *db, int64_t id, const char *text, const char *expected_columns, int64_t param_count, const char *kinds) {
    char name[32];
    PGresult *res = NULL;
    for (int tries = 0;; tries++) {
        if (sl_pg_streaming(db) || !sl_pg_prepared(db, id, text, expected_columns, name)) return NULL;
#ifdef SLOPPY_USES_TASKS
        /* Cancelled while it was prepared: it isn't run, as nobody will take what it gives. */
        if (sl_unwinding) return NULL;
#endif
        const bool alone = !db->pending_used && PQtransactionStatus(db->conn) == PQTRANS_IDLE;
        res = sl_pg_run_trip(db, name, (int)param_count);
        ExecStatusType status = PQresultStatus(res);
        if (status == PGRES_TUPLES_OK || status == PGRES_COMMAND_OK) break;
        const bool stale = sl_pg_stale(res);
        if (stale) db->prepared[id] = 2;
        if (stale && alone && tries == 0 && PQtransactionStatus(db->conn) == PQTRANS_IDLE) {
            PQclear(res);
            continue;
        }
        sl_pg_note_result(db, res);
        PQclear(res);
        return NULL;
    }
#ifdef SLOPPY_USES_TASKS
    /* Cancelled while it waited: there's no one to take the result, and the caller is about to unwind. */
    if (sl_unwinding) {
        PQclear(res);
        return NULL;
    }
#endif
    SlPgRows *rows = malloc(sizeof(SlPgRows));
    rows->result = res;
    return rows;
}

/* A deadline is for the one statement it was set for, however that ends. */
static SlPgRows *sl_pg_run(SlPgDb *db, int64_t id, const char *text, const char *expected_columns, int64_t param_count, const char *kinds) {
    SlPgRows *rows = sl_pg_run_prepared(db, id, text, expected_columns, param_count, kinds);
    db->deadline_ns = 0;
    db->timed_out = false;
    return rows;
}

/* The next statement is cancelled if it isn't over in `ms`. That's timed on this side, so it costs the server nothing. */
static void sl_pg_deadline(SlPgDb *db, int64_t ms) { db->deadline_ns = sl_now_ns() + (uint64_t)ms * 1000000ull; }

/* Nothing's sent yet. The `begin`, and the `set local`s that end with the transaction, go in the same round trip as its first statement, so a transaction that runs
   none costs none, and a failure in them is that statement's. */
static bool sl_pg_begin(SlPgDb *db, int64_t isolation, bool read_only, int64_t statement_ms, int64_t lock_ms) {
    static const char *const LEVELS[] = {"", " isolation level read committed", " isolation level repeatable read", " isolation level serializable"};
    if (sl_pg_streaming(db)) return false;
    char text[128];
    snprintf(text, sizeof text, "begin%s%s%s", LEVELS[isolation], isolation && read_only ? "," : "", read_only ? " read only" : "");
    sl_pg_defer(db, text);
    if (statement_ms) {
        snprintf(text, sizeof text, "set local statement_timeout = %lld", (long long)statement_ms);
        sl_pg_defer(db, text);
    }
    if (lock_ms) {
        snprintf(text, sizeof text, "set local lock_timeout = %lld", (long long)lock_ms);
        sl_pg_defer(db, text);
    }
    db->begin_pending = true;
    return true;
}

/* What a transaction set has ended with it already. */
static void sl_pg_finish(SlPgDb *db) { (void)db; }

static void sl_pg_clear(SlPgRows *rows) {
    PQclear(rows->result);
    free(rows);
}

static int64_t sl_pg_rows(SlPgRows *rows) { return PQntuples(rows->result); }
static int64_t sl_pg_affected(SlPgRows *rows) { return strtoll(PQcmdTuples(rows->result), NULL, 10); }

static const char *sl_pg_value(SlPgRows *rows, int64_t row, int64_t column) {
    if (PQgetisnull(rows->result, (int)row, (int)column)) return NULL;
    return PQgetvalue(rows->result, (int)row, (int)column);
}

/* A statement whose rows come a batch at a time, in libpq's chunked mode, so `fetch` is how many are in each. It keeps the connection until it's read to the end or
   closed. 0 if it couldn't start, and the error fields say why. */
static int64_t sl_pg_stream_start(SlPgDb *db, int64_t id, const char *text, const char *expected_columns, int64_t param_count, int64_t fetch) {
    char name[32];
    if (sl_pg_streaming(db) || !sl_pg_prepared(db, id, text, expected_columns, name)) return 0;
#ifdef SLOPPY_USES_TASKS
    if (sl_unwinding) return 0;
#endif
    const bool in_transaction = sl_pg_in_transaction(db);
    const char *const *params = (const char *const *)db->params;
    /* What's pending goes first, in the same round trip. Its results are read here, so a failure in it is this statement's, and what comes after them is the
       stream's. */
    const int ahead = sl_pg_pending_count(db);
    if (ahead) {
        if (!PQenterPipelineMode(db->conn)) {
            sl_pg_note(db, "08006", PQerrorMessage(db->conn), NULL);
            return 0;
        }
        const bool sent = sl_pg_send_pending(db) && PQsendQueryPrepared(db->conn, name, (int)param_count, params, db->lengths, db->formats, 0);
        PGresult *res = sl_pg_gather(db, PQpipelineSync(db->conn), sent ? ahead : -1);
        const bool failed = !sent || PQresultStatus(res) == PGRES_FATAL_ERROR;
        if (failed && PQresultStatus(res) == PGRES_FATAL_ERROR) {
            sl_pg_note_result(db, res);
        } else if (failed) {
            sl_pg_note(db, "08006", PQerrorMessage(db->conn), NULL);
        }
        PQclear(res);
        if (failed) return 0;
        db->pipelined = true;
    } else if (!PQsendQueryPrepared(db->conn, name, (int)param_count, params, db->lengths, db->formats, 0)) {
        sl_pg_note(db, "08006", PQerrorMessage(db->conn), NULL);
        return 0;
    }
#ifdef LIBPQ_HAS_CHUNK_MODE
    PQsetChunkedRowsMode(db->conn, fetch > INT32_MAX ? INT32_MAX : (int)fetch);
#else
    (void)fetch;
    PQsetSingleRowMode(db->conn);
#endif
    db->stream_in_transaction = in_transaction;
    db->stream = ++db->streams;
#ifdef SLOPPY_USES_TASKS
    /* Cancelled while it waited for what was pending: no one will read the rows. */
    if (sl_unwinding) {
        sl_pg_stream_close(db, db->stream);
        return 0;
    }
#endif
    return db->stream;
}

/* A `.timeout` on a stream covers all of it, from here until it's read to the end or closed, and is checked whenever the stream waits for the server. */
static int64_t sl_pg_stream(SlPgDb *db, int64_t id, const char *text, const char *expected_columns, int64_t param_count, const char *kinds, int64_t fetch) {
    (void)kinds;
    db->timed_out = false;
    const int64_t stream = sl_pg_stream_start(db, id, text, expected_columns, param_count, fetch);
    if (!stream) db->deadline_ns = 0;
    return stream;
}

/* Reads results up to the next rows, which are left in `db->batch`, or to the end, which gives the connection back. `discard` drops rows on the way, as does being
   cancelled. Returns how many rows, 0 at the end, or -1 if it failed. */
static int64_t sl_pg_stream_read(SlPgDb *db, SlPgWait *wait, bool discard) {
    bool failed = false;
    for (;;) {
        (void)sl_pg_ready(db, wait);
        PGresult *res = PQgetResult(db->conn);
        if (!res) break;
        const ExecStatusType status = PQresultStatus(res);
        const bool rows = status == PGRES_SINGLE_TUPLE || status == PGRES_TUPLES_OK
#ifdef LIBPQ_HAS_CHUNK_MODE
                          || status == PGRES_TUPLES_CHUNK
#endif
            ;
        if (rows && PQntuples(res) > 0 && !discard && !failed && !wait->cancelling) {
            db->batch = res;
            return PQntuples(res);
        }
#ifdef SLOPPY_USES_TASKS
        /* Only a dynamic query that was dropped leaves a COPY going, and nothing will send or read its rows now. */
        if (status == PGRES_COPY_IN || status == PGRES_COPY_OUT) {
            PQclear(res);
            if (status == PGRES_COPY_IN) {
                PQputCopyEnd(db->conn, "the query that began it was dropped");
            } else {
                sl_pg_past_copy(db, wait);
            }
            continue;
        }
#endif
        if (!rows && status != PGRES_COMMAND_OK && !failed) {
            sl_pg_note_result(db, res);
            failed = true;
        }
        PQclear(res);
        if (PQstatus(db->conn) == CONNECTION_BAD) break;
    }
    /* One sent behind what was pending has the end of its round trip to read still, and is then out of pipeline mode. */
    if (db->pipelined) {
        db->pipelined = false;
        while (PQstatus(db->conn) != CONNECTION_BAD) {
            (void)sl_pg_ready(db, wait);
            PGresult *res = PQgetResult(db->conn);
            const bool end = !res || PQresultStatus(res) == PGRES_PIPELINE_SYNC;
            PQclear(res);
            if (end) break;
        }
        sl_pg_unpipeline(db);
    }
    /* A connection that's gone doesn't always have a result to say so. */
    if (!failed && PQstatus(db->conn) == CONNECTION_BAD) {
        sl_pg_note(db, "08006", PQerrorMessage(db->conn), NULL);
        failed = true;
    }
    db->stream = 0;
    db->stream_orphaned = false;
    sl_db_reader_forget(&db->reader);
    db->deadline_ns = 0;
    return failed ? -1 : 0;
}

/* What `stream`'s `DbStream` holds, which its drop ends it with. */
static SlDbReader *sl_pg_stream_reader(SlPgDb *db, int64_t stream) {
    SlDbReader *reader = malloc(sizeof *reader);
    if (!reader) abort();
    *reader = (SlDbReader){stream && db->stream == stream ? db : NULL, stream};
    if (reader->db) db->reader = reader;
    return reader;
}

/* A `DbStream` was dropped before its stream ended: what's left is cancelled and read by the connection's next statement, as that waits. */
static void sl_pg_stream_drop(SlPgDb *db, int64_t stream) {
    if (db->stream == stream) db->stream_orphaned = true;
    db->reader = NULL;
}

/* A stream that isn't this connection's any more was ended before it was read to the end: its rows are gone, which reading it says. */
static const char *const SL_PG_STREAM_GONE = "this stream was ended before it was read to the end, as when the pool it's from took its connection back or its transaction "
                                             "was undone, so its rows are gone: read it inside `use` or the transaction";

/* How many rows are in the next batch, 0 once it's over, or -1 if it failed or isn't this connection's stream any more. A stream of 0 is one that's over. */
static int64_t sl_pg_stream_next(SlPgDb *db, int64_t stream) {
    PQclear(db->batch);
    db->batch = NULL;
    if (!stream) return 0;
    if (db->stream != stream) {
        sl_pg_note(db, "SL003", SL_PG_STREAM_GONE, NULL);
        return -1;
    }
    SlPgWait wait = {0};
#ifdef SLOPPY_USES_TASKS
    /* Everything else gets a turn between batches, whether or not the next is here already. */
    sl_yield();
    if (sl_unwinding) sl_pg_begin_cancel(db, &wait);
#endif
    const int64_t got = sl_pg_stream_read(db, &wait, false);
    sl_pg_wait_end(&wait);
    return got;
}

static const char *sl_pg_stream_value(SlPgDb *db, int64_t row, int64_t column) {
    if (PQgetisnull(db->batch, (int)row, (int)column)) return NULL;
    return PQgetvalue(db->batch, (int)row, (int)column);
}

/* Ends stream `stream` if it's still going, or whichever one is if `stream` is 0. Outside a transaction what's left is cancelled. Inside one, a cancel would fail the whole
   transaction, so what's left is read and dropped instead. */
static void sl_pg_stream_close(SlPgDb *db, int64_t stream) {
    if (!db->stream || (stream && db->stream != stream)) return;
    /* A query of `import std/dynamicsql`'s ends itself, and knows it has. */
    if (db->holder) {
        db->end_holder(db->holder, false);
        return;
    }
    PQclear(db->batch);
    db->batch = NULL;
    /* Closing it isn't the stream running out of time, and inside a transaction a cancel would fail all of it. */
    db->deadline_ns = 0;
    SlPgWait wait = {0};
    if (!db->stream_in_transaction && PQstatus(db->conn) != CONNECTION_BAD) sl_pg_begin_cancel(db, &wait);
    (void)sl_pg_stream_read(db, &wait, true);
    sl_pg_wait_end(&wait);
}

static bool sl_pg_healthy(SlPgDb *db) { return PQstatus(db->conn) == CONNECTION_OK && !db->stream; }

/* `check()`: one round trip, with `ms` to come back. A connection that's late, or whose task is stopped while it waits, is given up on there and then, so it can't be
   used after a failed check. */
static bool sl_pg_check(SlPgDb *db, int64_t ms) {
    if (sl_pg_streaming(db)) return false;
    db->deadline_ns = sl_now_ns() + (uint64_t)ms * 1000000ull;
    db->timed_out = false;
    db->checking = true;
    PGresult *res = sl_pg_collect(db, PQsendQuery(db->conn, "select 1"));
    db->checking = false;
    const bool ok = PQresultStatus(res) == PGRES_TUPLES_OK;
    if (!ok && db->timed_out) {
        sl_pg_note(db, "57014", "the database didn't answer a check in time", NULL);
    } else if (!ok && PQresultErrorField(res, PG_DIAG_SQLSTATE)) {
        sl_pg_note_result(db, res);
    } else if (!ok) {
        sl_pg_note(db, "08006", PQerrorMessage(db->conn), NULL);
    }
    PQclear(res);
    db->deadline_ns = 0;
    db->timed_out = false;
    return ok;
}

/* What a pool asks of a connection it hasn't lent for a while before lending it: a check, so one the server or something in between has gone quiet on is closed
   after 2 s, rather than holding the `use` for good. */
static bool sl_pg_ping(SlPgDb *db) { return sl_pg_check(db, 2000); }

#if defined(SLOPPY_USES_TASKS) && defined(SLOPPY_USES_NOTIFY)

/* What `import std/notify` needs of a connection that only listens. One task owns it, on the thread that opened it, and nothing else touches it. `codegen.odin`
   defines `SLOPPY_USES_NOTIFY` only in a program that imports it, so no other program has any of this, the two globals included. */

/* The notification last read, until the next wait. A wait and the reads after it have nothing between them that gives way, so one per thread will do. */
__attribute__((weak)) _Thread_local PGnotify *sl_pg_heard;
/* How full the server's queue was when it was last asked, from 0 to 1. */
__attribute__((weak)) _Thread_local double sl_pg_queue_used;

/* Waits for a notification, for at most `ms`. 1 with one to read, 0 if the time ran out or something woke it with `sl_pg_notify_wake`, -1 if the connection
   is gone, and -2 if the task was stopped.

   It never parks before it has looked: what libpq already holds is given first, then what the socket has is read, and only when both are empty does it wait.
   The reactor says when something changes, not what's there, so a wait that started with bytes unread would never end. The caller reads what it's been
   asked to do right before it calls this, and nothing here gives way before the park, which is what makes a wake safe: one sent while this task was running
   is lost, but then the caller has already seen why it was sent. Over TLS it looks again every `SL_PG_LOOK_AGAIN_NS`, as OpenSSL can hold bytes that the
   socket doesn't show. */
/* The next notification libpq has read, if there's one. What was heard before is freed here and not only where a wait starts: another hub of this thread
   may have heard one while this one was parked. */
static bool sl_pg_hear(PGconn *conn) {
    if (sl_pg_heard) PQfreemem(sl_pg_heard);
    return (sl_pg_heard = PQnotifies(conn)) != NULL;
}

static int64_t sl_pg_notify_wait(SlPgDb *db, int64_t ms) {
    if (sl_pg_heard) {
        PQfreemem(sl_pg_heard);
        sl_pg_heard = NULL;
    }
    PGconn *conn = db->conn;
    const int fd = conn ? PQsocket(conn) : -1;
    if (fd < 0) return -1;
    const bool tls = PQsslInUse(conn);
    const uint64_t deadline = sl_now_ns() + (uint64_t)(ms < 0 ? 0 : ms) * 1000000ull;
    for (;;) {
        if (PQflush(conn) < 0) return -1;
        if (sl_pg_hear(conn)) return 1;
        struct pollfd there = {.fd = fd, .events = POLLIN};
        const bool readable = poll(&there, 1, 0) > 0;
        if (readable || tls) {
            if (!PQconsumeInput(conn)) return -1;
            if (sl_pg_hear(conn)) return 1;
            /* What was there has been read, and there may be more behind it. */
            if (readable) continue;
        }
        const uint64_t now = sl_now_ns();
        if (now >= deadline) return 0;
        uint64_t until = deadline;
        if (tls && now + SL_PG_LOOK_AGAIN_NS < until) until = now + SL_PG_LOOK_AGAIN_NS;
        const SlFdWait waited = sl_fd_wait(fd, false, until);
        if (waited == SL_FD_CANCELLED) return -2;
        if (waited == SL_FD_TIMEOUT) continue;
        /* The socket, or a wake. If nothing has come, it was a wake, and the caller looks at what it's been asked. */
        if (!PQconsumeInput(conn)) return -1;
        if (sl_pg_hear(conn)) return 1;
        return 0;
    }
}

static const char *sl_pg_notify_channel(void) { return sl_pg_heard ? sl_pg_heard->relname : ""; }
static const char *sl_pg_notify_payload(void) { return sl_pg_heard ? sl_pg_heard->extra : ""; }

/* `LISTEN`, or `UNLISTEN`, for each name in `names`, one to a line, as one round trip, so they all take effect at one commit. Each name is quoted, so it's
   the same name `pg_notify` is given as text. It has 10 s, after which the connection is given up on, as a check's is. */
static bool sl_pg_listen(SlPgDb *db, const char *names, bool on) {
    if (sl_pg_streaming(db)) return false;
    /* A quoted name is at most twice as long, with its quotes, and each has a word and a `;` before it. */
    size_t room = 32;
    for (const char *at = names; *at; at++) room += *at == '\n' ? 16 : 2;
    char *text = malloc(room), *out = text;
    if (!text) abort();
    for (const char *at = names; *at;) {
        const char *end = strchr(at, '\n');
        const size_t length = end ? (size_t)(end - at) : strlen(at);
        if (length) {
            char *quoted = PQescapeIdentifier(db->conn, at, length);
            if (!quoted) {
                sl_pg_note(db, "08006", PQerrorMessage(db->conn), NULL);
                free(text);
                return false;
            }
            out += sprintf(out, "%s%s %s", out == text ? "" : "; ", on ? "listen" : "unlisten", quoted);
            PQfreemem(quoted);
        }
        at += length + (end ? 1 : 0);
    }
    if (out == text) {
        free(text);
        return true;
    }
    db->deadline_ns = sl_now_ns() + 10000000000ull;
    db->timed_out = false;
    db->checking = true;
    PGresult *res = sl_pg_collect(db, PQsendQuery(db->conn, text));
    db->checking = false;
    free(text);
    const bool ok = PQresultStatus(res) == PGRES_COMMAND_OK;
    if (!ok && db->timed_out) {
        sl_pg_note(db, "57014", "the database didn't answer a LISTEN in time", NULL);
    } else if (!ok && PQresultErrorField(res, PG_DIAG_SQLSTATE)) {
        sl_pg_note_result(db, res);
    } else if (!ok) {
        sl_pg_note(db, "08006", PQerrorMessage(db->conn), NULL);
    }
    PQclear(res);
    db->deadline_ns = 0;
    db->timed_out = false;
    return ok;
}

/* How many names the session listens to, as the server has it, or -1 if it didn't say within `ms`, after which the connection is given up on, as with
   `sl_pg_check`. It asks how full the notification queue is in the same round trip, for `sl_pg_notify_queue`. */
static int64_t sl_pg_listening(SlPgDb *db, int64_t ms) {
    if (sl_pg_streaming(db)) return -1;
    db->deadline_ns = sl_now_ns() + (uint64_t)ms * 1000000ull;
    db->timed_out = false;
    db->checking = true;
    PGresult *res = sl_pg_collect(db, PQsendQuery(db->conn, "select (select count(*) from pg_listening_channels()), pg_notification_queue_usage()"));
    db->checking = false;
    int64_t count = -1;
    if (PQresultStatus(res) == PGRES_TUPLES_OK && PQntuples(res) == 1) {
        count = strtoll(PQgetvalue(res, 0, 0), NULL, 10);
        sl_pg_queue_used = strtod(PQgetvalue(res, 0, 1), NULL);
    } else if (db->timed_out) {
        sl_pg_note(db, "57014", "the database didn't answer a check in time", NULL);
    } else if (PQresultErrorField(res, PG_DIAG_SQLSTATE)) {
        sl_pg_note_result(db, res);
    } else {
        sl_pg_note(db, "08006", PQerrorMessage(db->conn), NULL);
    }
    PQclear(res);
    db->deadline_ns = 0;
    db->timed_out = false;
    return count;
}

static double sl_pg_notify_queue(void) { return sl_pg_queue_used; }

/* Where the task that owns `db` parks, for `sl_pg_notify_wake`: this thread, the socket, and which registering of it this is. They're plain numbers, so
   they can be kept where any thread reads them. */
static int64_t sl_pg_notify_thread(void) { return (int64_t)(intptr_t)sl_fd_thread(); }
static int64_t sl_pg_notify_fd(SlPgDb *db) { return db->conn ? PQsocket(db->conn) : -1; }
static int64_t sl_pg_notify_epoch(SlPgDb *db) { return db->conn && PQsocket(db->conn) >= 0 ? (int64_t)sl_fd_epoch(PQsocket(db->conn)) : 0; }

/* From any thread: a task parked in `sl_pg_notify_wait` on that socket returns 0. It keeps nothing for later, so one that isn't parked there hears nothing. */
static void sl_pg_notify_wake(int64_t thread, int64_t fd, int64_t epoch) {
    if (thread && fd >= 0 && epoch) sl_fd_wake((void *)(intptr_t)thread, (int)fd, false, (uint64_t)epoch);
}

static int64_t sl_pg_notify_pid(void) { return (int64_t)getpid(); }

#endif

/* `db.migrate()`'s record of what each package has applied, in a transaction it has begun. The lock keeps two processes starting at once from both applying
   the same migration, and from racing to create this table, which `if not exists` alone doesn't. */
static bool sl_pg_ledger_open(SlPgDb *db) {
    return sl_pg_exec(db, "select pg_advisory_xact_lock(8317145140560489831); "
                          "create table if not exists sloppy_migrations (package text not null, database text not null, number bigint not null, "
                          "checksum text not null, applied_at timestamptz not null default now(), primary key (package, database, number))");
}

/* The checksums of what's been applied, in order, one to a line, or NULL if they couldn't be read. */
static const char *sl_pg_ledger_read(SlPgDb *db, const char *package, const char *database) {
    static _Thread_local char *out;
    if (sl_pg_streaming(db)) return NULL;
    const char *const params[] = {package, database};
    PGresult *res = sl_pg_send_params(db, "select checksum from sloppy_migrations where package = $1 and database = $2 order by number", 2, params);
    if (PQresultStatus(res) != PGRES_TUPLES_OK) {
        sl_pg_note_result(db, res);
        PQclear(res);
        return NULL;
    }
    size_t size = 1;
    for (int r = 0; r < PQntuples(res); r++) size += strlen(PQgetvalue(res, r, 0)) + 1;
    free(out);
    out = malloc(size);
    char *at = out;
    for (int r = 0; r < PQntuples(res); r++) at += sprintf(at, "%s%s", r ? "\n" : "", PQgetvalue(res, r, 0));
    *at = 0;
    PQclear(res);
    return out;
}

/* One migration, and the row that says it's been applied, in the transaction `sl_pg_ledger_open` was given. */
static bool sl_pg_ledger_apply(SlPgDb *db, const char *package, const char *database, int64_t number, const char *checksum, const char *script) {
    if (!sl_pg_exec(db, script)) return false;
    char text[32];
    snprintf(text, sizeof text, "%lld", (long long)number);
    const char *const params[] = {package, database, text, checksum};
    PGresult *res = sl_pg_send_params(db, "insert into sloppy_migrations (package, database, number, checksum) values ($1, $2, $3, $4)", 4, params);
    const bool ok = PQresultStatus(res) == PGRES_COMMAND_OK;
    if (!ok) sl_pg_note_result(db, res);
    PQclear(res);
    return ok;
}

/* A connection another process opened before a fork belongs to that process. Ending it would end that process's session, and here its socket may be closed and its
   number reused, so nothing is sent or closed. libpq's part of it stays until the process ends, and its release frees the rest. */
static void sl_pg_abandon(SlPgDb *db) {
    PQclear(db->batch);
    db->batch = NULL;
    db->conn = NULL;
}

/* PostgreSQL's text form of a one-dimensional array: {a,"b c",NULL}. */
static const char *sl_pg_array_scan(const char *at, char *out, bool *is_null) {
    size_t n = 0;
    *is_null = false;
    if (*at == '"') {
        at++;
        while (*at && *at != '"') {
            if (*at == '\\' && at[1]) at++;
            if (out) out[n] = *at;
            n++;
            at++;
        }
        if (*at == '"') at++;
    } else {
        const char *start = at;
        while (*at && *at != ',' && *at != '}') {
            if (out) out[n] = *at;
            n++;
            at++;
        }
        if (n == 4 && strncmp(start, "NULL", 4) == 0) *is_null = true;
    }
    if (out) out[n] = 0;
    return at;
}

/* Where a one-dimensional array's elements start, past its `{`, and past the `[0:2]=` in front that says where it starts when that isn't 1. NULL for
   anything else: an array of more dimensions, as `{{1,2},{3,4}}` or `[1:2][1:2]={{1,2},{3,4}}`, and text that isn't an array. */
static const char *sl_pg_array_start(const char *text) {
    if (*text == '[') {
        while (*text && *text != ']') text++;
        if (text[0] != ']' || text[1] != '=') return NULL;
        text += 2;
    }
    if (text[0] != '{' || text[1] == '{') return NULL;
    return text + 1;
}

/* Where the next element of the array `sl_pg_array_count` last counted on this thread starts. It's `weak`, as `sl_pg_connect_failure` is, since a
   program's C is split into files that each have this header, and the count and the reading of the elements can be in different ones. */
__attribute__((weak)) _Thread_local const char *sl_pg_array_at;

/* How many elements, or -1 for what `sl_pg_array_start` can't read. It also starts `sl_pg_array_next` on this array. */
static int64_t sl_pg_array_count(const char *text) {
    const char *at = sl_pg_array_start(text);
    sl_pg_array_at = at;
    if (!at) return -1;
    if (*at == '}') return 0;
    int64_t count = 1;
    bool is_null;
    for (;;) {
        at = sl_pg_array_scan(at, NULL, &is_null);
        if (*at != ',') return count;
        at++;
        count++;
    }
}

/* The next element of the array `sl_pg_array_count` last counted on this thread, or NULL for a NULL, called once for each it counted, with nothing
   else counted between. So the array is read once, and its text isn't passed again for each element, which would have it looked through for a NUL
   byte each time: that made 50,000 elements take 85 ms. */
static const char *sl_pg_array_next(void) {
    static _Thread_local char *element;
    static _Thread_local size_t room;
    const char *at = sl_pg_array_at;
    bool is_null;
    const char *end = sl_pg_array_scan(at, NULL, &is_null);
    if ((size_t)(end - at) + 1 > room) {
        room = (size_t)(end - at) * 2 + 32;
        free(element);
        element = malloc(room);
        if (!element) abort();
    }
    sl_pg_array_scan(at, element, &is_null);
    sl_pg_array_at = *end == ',' ? end + 1 : end;
    return is_null ? NULL : element;
}

/* Whether `sl_pg_array_next` read to the end of `text`, which is given again so that it's held until then. */
static bool sl_pg_array_end(const char *text) {
    const char *at = sl_pg_array_at;
    return at && at >= text && at[0] == '}' && at[1] == 0;
}

/* An element in array syntax, for sending a list as one parameter. */
static const char *sl_pg_array_quote(const char *text) {
    static _Thread_local char *quoted;
    free(quoted);
    quoted = malloc(strlen(text) * 2 + 3);
    char *out = quoted;
    *out++ = '"';
    for (const char *at = text; *at; at++) {
        if (*at == '"' || *at == '\\') *out++ = '\\';
        *out++ = *at;
    }
    *out++ = '"';
    *out = 0;
    return quoted;
}

/* A list of rows, as `values ${rows}` and `in (${list})` send it: an array per column, which `unnest` reads, built here as the generated code
   gives each row's values. A number, a bool, text and a `timestamptz` are in PostgreSQL's binary form, which the server reads about three times
   faster than text and this side makes without any text at all. Anything else is the array's text, as before. A column's kind says which:

     i int8   4 int4   2 int2   f float8   b bool   s text   z timestamptz, from nanoseconds since 1970   t anything else, as text
     - not in the list: the same in every row, so the generated code sets it once as an ordinary parameter

   They nest, as a row's value can come from a query of its own on the same connection. */
typedef struct SlPgColumn {
    char kind;
    bool has_null;
    int64_t count;
    char *data;
    size_t used, room;
} SlPgColumn;

typedef struct SlPgList {
    struct SlPgList *outer;
    int64_t first, width, at;
    SlPgColumn columns[];
} SlPgList;

static void sl_pg_put(SlPgColumn *column, const void *data, size_t size) {
    if (column->used + size > column->room) {
        column->room = column->room * 2 + size + 64;
        column->data = realloc(column->data, column->room);
        if (!column->data) abort();
    }
    memcpy(column->data + column->used, data, size);
    column->used += size;
}

static void sl_pg_put32(SlPgColumn *column, uint32_t value) {
    const unsigned char bytes[4] = {(unsigned char)(value >> 24), (unsigned char)(value >> 16), (unsigned char)(value >> 8), (unsigned char)value};
    sl_pg_put(column, bytes, 4);
}

static void sl_pg_put_be(SlPgColumn *column, uint64_t value, int size) {
    unsigned char bytes[8];
    for (int i = 0; i < size; i++) bytes[i] = (unsigned char)(value >> (8 * (size - 1 - i)));
    sl_pg_put32(column, (uint32_t)size);
    sl_pg_put(column, bytes, (size_t)size);
}

/* Starts a list of `count` rows whose values go in the parameters from `first` on, one column for each letter of `kinds`. `at` is SQLite's. */
static void sl_pg_rows_begin(SlPgDb *db, int64_t first, const char *kinds, int64_t count, int64_t at) {
    (void)at;
    const int64_t width = (int64_t)strlen(kinds);
    if (first < 0 || first + width > SL_PG_MAX_PARAMS) sl_panic("SQL", "a query can send at most 256 parameters");
    SlPgList *list = calloc(1, sizeof(SlPgList) + (size_t)width * sizeof(SlPgColumn));
    if (!list) abort();
    list->outer = db->list;
    list->first = first;
    list->width = width;
    db->list = list;
    for (int64_t c = 0; c < width; c++) {
        SlPgColumn *column = &list->columns[c];
        column->kind = kinds[c];
        if (column->kind == '-') continue;
        /* Room for the binary header, filled in at the end, or the text's brace, and a guess at the rest. */
        column->room = (size_t)count * (column->kind == 't' || column->kind == 's' ? 16 : 12) + 32;
        column->data = malloc(column->room);
        if (!column->data) abort();
        if (column->kind == 't') {
            sl_pg_put(column, "{", 1);
        } else {
            column->used = 20;
        }
    }
}

static SlPgColumn *sl_pg_cell(SlPgDb *db) {
    SlPgList *list = db->list;
    SlPgColumn *column;
    do {
        column = &list->columns[list->at];
        list->at = list->at + 1 == list->width ? 0 : list->at + 1;
    } while (column->kind == '-');
    if (column->kind == 't' && column->count > 0) sl_pg_put(column, ",", 1);
    column->count++;
    return column;
}

static void sl_pg_cell_int(SlPgDb *db, int64_t value) {
    SlPgColumn *column = sl_pg_cell(db);
    switch (column->kind) {
    case '4': sl_pg_put_be(column, (uint64_t)value, 4); break;
    case '2': sl_pg_put_be(column, (uint64_t)value, 2); break;
    case 'z': {
        /* Microseconds since 2000. The fraction of a second is rounded as the server rounds what `Instant.toString` writes: as a double,
           which this division makes exactly as `strtod` would, times a million, to the nearest and to even at a half. */
        int64_t seconds = value / 1000000000, nanos = value % 1000000000;
        if (nanos < 0) {
            nanos += 1000000000;
            seconds -= 1;
        }
        const double micros = (double)nanos / 1e9 * 1000000;
        int64_t whole = (int64_t)micros;
        const double rest = micros - (double)whole;
        if (rest > 0.5 || (rest == 0.5 && (whole & 1))) whole++;
        sl_pg_put_be(column, (uint64_t)((seconds - 946684800) * 1000000 + whole), 8);
        break;
    }
    default: sl_pg_put_be(column, (uint64_t)value, 8); break;
    }
}

static void sl_pg_cell_float(SlPgDb *db, double value) {
    uint64_t bits;
    memcpy(&bits, &value, 8);
    sl_pg_put_be(sl_pg_cell(db), bits, 8);
}

static void sl_pg_cell_bool(SlPgDb *db, bool value) {
    SlPgColumn *column = sl_pg_cell(db);
    sl_pg_put32(column, 1);
    sl_pg_put(column, value ? "\1" : "\0", 1);
}

static void sl_pg_cell_text(SlPgDb *db, const char *text) {
    SlPgColumn *column = sl_pg_cell(db);
    const size_t length = strlen(text);
    if (column->kind == 's') {
        sl_pg_put32(column, (uint32_t)length);
        sl_pg_put(column, text, length);
        return;
    }
    /* What `sl_pg_array_quote` makes. */
    if (column->used + length * 2 + 3 > column->room) {
        column->room = column->room * 2 + length * 2 + 64;
        column->data = realloc(column->data, column->room);
        if (!column->data) abort();
    }
    char *out = column->data + column->used;
    *out++ = '"';
    for (const char *at = text; *at; at++) {
        if (*at == '"' || *at == '\\') *out++ = '\\';
        *out++ = *at;
    }
    *out++ = '"';
    column->used = (size_t)(out - column->data);
}

static void sl_pg_cell_null(SlPgDb *db) {
    SlPgColumn *column = sl_pg_cell(db);
    column->has_null = true;
    if (column->kind == 't') {
        sl_pg_put(column, "NULL", 4);
    } else {
        sl_pg_put32(column, 0xffffffffu);
    }
}

/* The arrays become the list's parameters. */
static void sl_pg_rows_end(SlPgDb *db) {
    SlPgList *list = db->list;
    for (int64_t c = 0; c < list->width; c++) {
        SlPgColumn *column = &list->columns[c];
        if (column->kind == '-') continue;
        const int64_t index = list->first + c;
        free(db->params[index]);
        if (column->kind == 't') {
            sl_pg_put(column, "}", 2);
            db->formats[index] = 0;
        } else {
            static const uint32_t OIDS[128] = {['i'] = 20, ['4'] = 23, ['2'] = 21, ['f'] = 701, ['b'] = 16, ['s'] = 25, ['z'] = 1184};
            const size_t used = column->used;
            column->used = 0;
            /* No elements is no dimensions. */
            sl_pg_put32(column, column->count ? 1 : 0);
            sl_pg_put32(column, column->has_null);
            sl_pg_put32(column, OIDS[(unsigned char)column->kind]);
            sl_pg_put32(column, (uint32_t)column->count);
            sl_pg_put32(column, 1);
            column->used = column->count ? used : 12;
            db->lengths[index] = (int)column->used;
            db->formats[index] = 1;
        }
        db->params[index] = column->data;
        column->data = NULL;
    }
}

/* After the statement, or a failure on the way to it: what's left of the list is let go. The generated code defers this, so a list never
   outlives its statement. */
static void sl_pg_rows_done(SlPgDb *db) {
    SlPgList *list = db->list;
    if (!list) return;
    db->list = list->outer;
    /* What a later statement sets in these parameters is text again. */
    for (int64_t c = 0; c < list->width; c++) {
        free(list->columns[c].data);
        db->formats[list->first + c] = 0;
    }
    free(list);
}

/* The state as a statement's violations are told apart by: 23001, `restrict_violation`, which PostgreSQL 18 is said to send for a foreign key
   with `on delete restrict` or `on update restrict`, is a foreign key's 23503. Here rather than in each statement, which stays one comparison. At the end,
   so no line above moves: an invariant's message has its line. */
static const char *sl_pg_error_violation_state(SlPgDb *db) { return strcmp(db->state, "23001") == 0 ? "23503" : db->state; }

#endif
