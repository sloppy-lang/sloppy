/* PostgreSQL for generated code, on top of libpq.

   Each query in a program has a number, and is prepared the first time a connection runs it. That's also when the columns the compiler worked out from the schema
   are compared with what the server says, so a schema that has moved on gives a clear error rather than a confusing one later.

   A database call doesn't hold up the program's other tasks. libpq never waits here, so that its connection can be waited for with sloppy.h's functions for that,
   which hold the thread in a program without tasks. So nothing here asks which kind of program it's in. */
#include "sl_pg_own.h"
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <sys/socket.h>
#include <sys/stat.h>

/* For size, as nearly all the time of a statement is the server's, and a program with a database has most of this. */
#pragma clang attribute push(__attribute__((minsize)), apply_to = function)

static void sl_db_reader_forget(SlDbReader **reader) {
    if (*reader) (*reader)->db = NULL;
    *reader = NULL;
}

/* Why this thread's last connect failed, and whether that was for what it was given, before anything was sent. */
static _Thread_local char *sl_pg_connect_failure;
static _Thread_local bool sl_pg_connect_refused;

/* An OAuth bearer token given to `Db.connect`, for PostgreSQL 18's OAUTHBEARER. libpq asks for one through a process-wide hook, so each
   connection's token is kept by its PGconn until its handshake ends, and the hook hands libpq a copy, wiped when libpq lets it go. A
   connection given no token gets what libpq would have done anyway. The hook is installed the first time a token is given, so a program
   that never gives one runs libpq unchanged. An older libpq has no hook, and giving it a token fails the connect. */
#ifdef LIBPQ_HAS_PROMPT_OAUTH_DEVICE
typedef struct SlPgToken {
    PGconn *conn;
    char *token;
    struct SlPgToken *next;
} SlPgToken;
static pthread_mutex_t sl_pg_tokens_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_once_t sl_pg_hook_once = PTHREAD_ONCE_INIT;
static SlPgToken *sl_pg_tokens;
static PQauthDataHook_type sl_pg_next_hook;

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

void sl_pg_note(SlPgDb *db, const char *state, const char *message, const char *constraint) {
    snprintf(db->state, sizeof db->state, "%s", state ? state : "");
    free(db->message);
    free(db->constraint);
    db->message = strdup(message ? message : "");
    db->constraint = strdup(constraint ? constraint : "");
}

void sl_pg_note_result(SlPgDb *db, PGresult *res) {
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

/* The URL's `connect_timeout`, or the default, in ns. 0 is none, and less than 2 s is 2, as it is where libpq keeps to it. */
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

/* A socket whose handshake has run past `connect_timeout`, which libpq only keeps to where it does the waiting itself. It's shut down, which libpq takes as it
   takes a server that refused while connecting, and goes on to the URL's next address or host, if there is one, and otherwise as the server having gone. False if
   this one has been shut down already and still isn't over a second later, to stop waiting on it. */
static bool sl_pg_late(int fd, bool *shut, uint64_t *deadline, uint64_t now) {
    if (*shut) return false;
    shutdown(fd, SHUT_RDWR);
    *shut = true;
    *deadline = now + 1000000000ull;
    return true;
}

/* How long the server gets to answer a cancel before the connection is given up on, as one that's gone quiet can take for ever. */
#define SL_PG_CANCEL_GRACE_NS 5000000000ull
/* How long after a cancel the next is sent, if the statement hasn't answered, doubling each time up to 16 times this. The server only acts on a cancel while it's
   running a statement: one that comes while it's still reading the statement, as a large list of rows takes a while to read, is dropped. */
#define SL_PG_CANCEL_AGAIN_NS 10000000ull

/* A cancel on its way, which is its thread's alone. */
typedef struct SlPgCancel {
    PGcancel *cancel;
    int arrived; /* the end of a pipe to write to, for who waits at the other */
} SlPgCancel;

/* PQcancel opens a connection of its own and waits for it, for minutes if the server's gone. It returns once the server has closed that connection, which it does
   after it has signalled the statement's process, so from then on the cancel can't land on a later statement. */
static void *sl_pg_send_cancel(void *arg) {
    SlPgCancel *sending = arg;
    char why[256];
    PQcancel(sending->cancel, why, sizeof why);
    PQfreeCancel(sending->cancel);
    (void)!write(sending->arrived, "", 1);
    close(sending->arrived);
    free(sending);
    return NULL;
}

/* Whether the cancel last sent has got there, waiting for at most `ns` to hear it. Only reading the pipe tells, as SL_READY can come too soon. */
static bool sl_pg_cancel_arrived(SlPgWait *wait, int64_t ns) {
    char said;
    if (!wait->sending) return true;
    if (sl_wait_fd(wait->arrived, SL_TO_READ | SL_ANYWAY, ns) != SL_READY || read(wait->arrived, &said, 1) < 0) return false;
    close(wait->arrived);
    wait->sending = false;
    return true;
}

/* Sends a cancel, unless the last one is still on its way. It goes on a thread of its own, which takes no signals: not the program's, and not the one for writing
   to a pipe that nobody reads any more. */
static void sl_pg_cancel_again(SlPgDb *db, SlPgWait *wait) {
    const uint64_t now = sl_now_ns();
    if (!sl_pg_cancel_arrived(wait, 0)) {
        wait->again = now + 1000000ull;
        return;
    }
    wait->again = now + (SL_PG_CANCEL_AGAIN_NS << (wait->sent < 4 ? wait->sent : 4));
    wait->sent++;
    PGcancel *cancel = PQgetCancel(db->conn);
    int ends[2];
    if (!cancel || pipe(ends) != 0) {
        PQfreeCancel(cancel);
        return;
    }
    fcntl(ends[0], F_SETFD, FD_CLOEXEC);
    fcntl(ends[1], F_SETFD, FD_CLOEXEC);
    fcntl(ends[0], F_SETFL, O_NONBLOCK);
    SlPgCancel *sending = malloc(sizeof *sending);
    if (!sending) abort();
    *sending = (SlPgCancel){cancel, ends[1]};
    wait->arrived = ends[0];
    wait->sending = true;
    sigset_t all, before;
    sigfillset(&all);
    pthread_sigmask(SIG_SETMASK, &all, &before);
    pthread_t thread;
    if (pthread_create(&thread, NULL, sl_pg_send_cancel, sending) == 0) pthread_detach(thread);
    else sl_pg_send_cancel(sending);
    pthread_sigmask(SIG_SETMASK, &before, NULL);
}

/* From here on what waits goes on until the server has said what became of the statement, whether or not the task is cancelled, so that the connection stays
   usable. `sl_pg_ready` sends the cancel again until the statement answers, and `sl_pg_wait_end` is called once it has. */
void sl_pg_begin_cancel(SlPgDb *db, SlPgWait *wait) {
    if (wait->cancelling) return;
    wait->cancelling = true;
    wait->give_up = sl_now_ns() + SL_PG_CANCEL_GRACE_NS;
    /* A check's connection isn't kept once it's late, so there's nothing to keep usable, and a server that's gone quiet isn't waited on to hear a cancel. */
    if (db->checking) {
        shutdown(PQsocket(db->conn), SHUT_RDWR);
        return;
    }
    sl_pg_cancel_again(db, wait);
}

/* A statement can finish while a cancel is on its way, which would then hit the next statement, so the next isn't sent until it has arrived, when the server
   ignores it, as nothing's running. One that hasn't arrived in the grace period never will, and rather than risk it, the connection is given up on. */
void sl_pg_wait_end(SlPgDb *db, SlPgWait *wait) {
    if (!wait->cancelling) return;
    wait->cancelling = false;
    for (;;) {
        const uint64_t now = sl_now_ns();
        if (sl_pg_cancel_arrived(wait, now < wait->give_up ? (int64_t)(wait->give_up - now) : 0)) return;
        if (now >= wait->give_up) break;
    }
    close(wait->arrived);
    wait->sending = false;
    shutdown(PQsocket(db->conn), SHUT_RDWR);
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

/* Waits until libpq has a result or the end of them, sending what it has yet to send. False if the connection's gone; PQgetResult then says why.

   It reads only when there's something to read. A statement that's just been sent has no answer yet, and the end of its results is usually in what was read with
   them, so reading first each time would be two reads that find nothing for every one that does. Over TLS it does read each time, for what OpenSSL can hold: see
   SL_PG_LOOK_AGAIN_NS. While there's more to send it waits to read too, as a server that's writing until this side reads takes no more. */
bool sl_pg_ready(SlPgDb *db, SlPgWait *wait) {
    PGconn *conn = db->conn;
    const int fd = PQsocket(conn);
    const bool tls = PQsslInUse(conn);
    bool readable = false;
    for (;;) {
        const int unsent = PQflush(conn);
        if (unsent < 0) return false;
        if (unsent == 0 && !PQisBusy(conn)) return true;
        if (readable || tls) {
            if (!PQconsumeInput(conn)) return false;
            if (unsent == 0 && !PQisBusy(conn)) return true;
        }
        uint64_t left = SL_PG_LOOK_AGAIN_NS;
        if (db->deadline_ns || wait->cancelling) {
            const uint64_t now = sl_now_ns();
            uint64_t next = now + left;
            if (!sl_pg_keep_time(db, wait, unsent != 0, now, &next)) {
                shutdown(fd, SHUT_RDWR);
                return false;
            }
            left = next > now ? next - now : 0;
        }
        const int what = (unsent ? SL_TO_READ | SL_TO_WRITE : SL_TO_READ) | (wait->cancelling ? SL_ANYWAY : 0);
        readable = sl_wait_fd(fd, what, (int64_t)left) != SL_CANCELLED;
        if (!readable) {
            db->stopped = true;
            sl_pg_begin_cancel(db, wait);
        }
    }
}

/* Waits until more of a COPY's rows can be read. */
SlWaited sl_pg_copy_wait(PGconn *conn, bool anyway) {
    return sl_wait_fd(PQsocket(conn), SL_TO_READ | (anyway ? SL_ANYWAY : 0), SL_PG_LOOK_AGAIN_NS);
}

/* Nothing here has anywhere to put COPY's rows: they're read and dropped. One that wants to be sent some is told there's none. */
static void sl_pg_past_copy(SlPgDb *db, SlPgWait *wait) {
    for (;;) {
        char *row = NULL;
        const int got = PQgetCopyData(db->conn, &row, 1);
        if (row) PQfreemem(row);
        if (got < 0) return;
        if (got > 0) continue;
        if (sl_pg_copy_wait(db->conn, wait->cancelling) == SL_CANCELLED) {
            db->stopped = true;
            sl_pg_begin_cancel(db, wait);
        }
        if (!PQconsumeInput(db->conn)) return;
    }
}

typedef struct SlPgStart {
    const char *const *keys, *const *values;
    PGconn *conn;
} SlPgStart;

static void sl_pg_start(void *arg) {
    SlPgStart *start = arg;
    start->conn = PQconnectStartParams(start->keys, start->values, 1);
}

/* libpq connects a step at a time without waiting, and what it needs the socket for next is waited for here. A name is looked up by the system, which takes as long
   as it takes, and libpq asks as it starts, so starting is a call that blocks. A second host in the URL is only looked up if the first fails, in a step that then
   holds the thread. libpq can move to another socket on the way, as OAuth's discovery does when it connects again, so the socket to wait on is asked for each
   time, and told apart by its inode, since a new socket can have the old one's number. Each socket has `connect_timeout`, as `sl_pg_late` says. */
static PGconn *sl_pg_open_conn(const char *const *keys, const char *const *values, const char *oauth_token, bool *timed_out) {
    SlPgStart start = {keys, values, NULL};
    const bool stopped = !sl_wait_call(sl_pg_start, &start);
    PGconn *conn = start.conn;
    if (!conn || stopped) return conn;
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
            fd = now;
            ino = seen.st_ino;
            deadline = limit ? sl_now_ns() + limit : 0;
            shut = false;
        }
        const uint64_t at = deadline ? sl_now_ns() : 0;
        const SlWaited waited = sl_wait_fd(fd, status == PGRES_POLLING_WRITING ? SL_TO_WRITE : SL_TO_READ, !deadline ? -1 : deadline > at ? (int64_t)(deadline - at) : 0);
        if (waited == SL_CANCELLED) break;
        if (waited == SL_TIMED_OUT) {
            *timed_out = true;
            if (!sl_pg_late(fd, &shut, &deadline, sl_now_ns())) break;
        }
        status = PQconnectPoll(conn);
    }
    sl_pg_token_done(conn);
    return conn;
}

/* What PQexec gives, from what a PQsend... started, watching for a deadline: the first failure, or the last result. A COPY's rows are read and dropped, and one
   that wants rows is told there are none. In pipeline mode, `statements` says how far: -1 is to the end of the round trip, which leaves the pipeline, and a count
   is to the end of that many statements' results, unless one fails, when it's to the end of the round trip too. */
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
        sl_pg_wait_end(db, &wait);
    }
    if (pipelined && !stopped) sl_pg_unpipeline(db);
    /* A connection that's gone doesn't always have a result to say so, and the last good one mustn't be taken for the answer. */
    if (!kept || (PQstatus(db->conn) == CONNECTION_BAD && PQresultStatus(kept) != PGRES_FATAL_ERROR)) {
        PQclear(kept);
        kept = PQmakeEmptyPGresult(db->conn, PGRES_FATAL_ERROR);
    }
    return kept;
}

PGresult *sl_pg_collect(SlPgDb *db, int sent) { return sl_pg_gather(db, sent, 0); }
static PGresult *sl_pg_send_text(SlPgDb *db, const char *text) { return sl_pg_collect(db, PQsendQuery(db->conn, text)); }
static PGresult *sl_pg_send_params(SlPgDb *db, const char *text, int count, const char *const *params) {
    return sl_pg_collect(db, PQsendQueryParams(db->conn, text, count, NULL, params, NULL, NULL, 0));
}

/* Whether the session's zone is a zone's name, of letters, digits, `/`, `_`, `+` and `-`, so it's one `-c` option and nothing more. */
static bool sl_pg_time_zone_fits(const char *zone) {
    const size_t n = strlen(zone);
    return n > 0 && n <= 64 && strspn(zone, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/_+-") == n;
}

/* The timeouts, in ms or 0 for none, go as `-c` options after any the URL has. A `zone` that isn't "" goes as `-c TimeZone=` before them, so a
   `TimeZone` the URL sets is the one the session has. An empty `application_name` is left to the URL. An OAuth token, or "" for none, is given to libpq
   when the server asks for one. */
SlPgDb *sl_pg_connect(const char *url, int64_t statement_ms, int64_t lock_ms, int64_t idle_ms, const char *application_name, const char *oauth_token, const char *zone) {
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
        PQfinish(conn);
        return NULL;
    }
    PQsetNoticeProcessor(conn, sl_pg_ignore_notice, NULL);
    PQsetnonblocking(conn, 1); /* so sending doesn't wait for the server either */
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

const char *sl_pg_connect_error(void) { return sl_pg_connect_failure ? sl_pg_connect_failure : ""; }
/* `22023` for what was refused before anything was sent, as a session's zone that isn't a zone's name, and otherwise `08000`. */
const char *sl_pg_connect_state(void) { return sl_pg_connect_refused ? "22023" : "08000"; }

/* Called by a `Db`'s last release as well as `close`, so it never waits: the server ends a transaction or stream that's still going, rolling back when the
   connection goes. One a forked worker inherited is its parent's, so it's only freed there, as `sl_pg_abandon` says. */
void sl_pg_close(SlPgDb *db) {
    /* A query still holding it is told, without waiting, and forgets this connection. */
    if (db->holder) db->end_holder(db->holder, true);
    sl_db_reader_forget(&db->reader);
    PQclear(db->batch);
    if (db->conn && db->pid == getpid()) PQfinish(db->conn);
    if (db->trace) fclose(db->trace);
    for (int i = 0; i < SL_PG_MAX_PARAMS; i++) free(db->params[i]);
    free(db->prepared);
    free(db->message);
    free(db->constraint);
    free(db->notices);
    free(db->pending);
    free(db);
}

const char *sl_pg_error_state(SlPgDb *db) { return db->state; }
const char *sl_pg_error_message(SlPgDb *db) { return db->message ? db->message : ""; }
const char *sl_pg_error_constraint(SlPgDb *db) { return db->constraint ? db->constraint : ""; }
/* The state as a statement's violations are told apart by: 23001, `restrict_violation`, which PostgreSQL 18 is said to send for a foreign key
   with `on delete restrict` or `on update restrict`, is a foreign key's 23503. Here rather than in each statement, which stays one comparison. */
const char *sl_pg_error_violation_state(SlPgDb *db) { return strcmp(db->state, "23001") == 0 ? "23503" : db->state; }

void sl_pg_param(SlPgDb *db, int64_t index, const char *value) {
    /* The compiler refuses a query with more, so only C that goes around it gets here. */
    if (index < 0 || index >= SL_PG_MAX_PARAMS) sl_panic("SQL", "a query can send at most 256 parameters");
    free(db->params[index]);
    db->params[index] = value ? strdup(value) : NULL;
}

/* A connection has one statement going at a time, and a stream keeps its own going until it's read to the end or closed. One whose reader was dropped
   is ended here first, since ending it meant waiting, which a release can't do. */
bool sl_pg_streaming(SlPgDb *db) {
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
PGresult *sl_pg_settle(SlPgDb *db) {
    char *joined = sl_pg_joined(db, NULL);
    if (!joined) return NULL;
    PGresult *res = sl_pg_send_text(db, joined);
    free(joined);
    if (PQresultStatus(res) != PGRES_COMMAND_OK) return res;
    PQclear(res);
    return NULL;
}

/* What the server will say of the transaction once it's heard what's pending: one whose `begin` hasn't gone yet is open. */
PGTransactionStatusType sl_pg_transaction_status(SlPgDb *db) { return db->begin_pending ? PQTRANS_INTRANS : PQtransactionStatus(db->conn); }

bool sl_pg_in_transaction(SlPgDb *db) { return sl_pg_transaction_status(db) != PQTRANS_IDLE; }

/* A `begin` that's still pending had no statement after it, so there's nothing to commit, and what else is pending is savepoints' releases, which committing does
   anyway. After a statement has failed, `commit` would be a rollback that reports success, so it isn't sent. */
bool sl_pg_commit(SlPgDb *db) {
    const bool begun = !db->begin_pending;
    sl_pg_forget_pending(db);
    if (!begun) return true;
    if (PQtransactionStatus(db->conn) == PQTRANS_INERROR) {
        sl_pg_note(db, "25P02", "a statement in this transaction failed and the error was dropped, so it can't commit", NULL);
        return false;
    }
    return sl_pg_exec(db, "commit");
}

/* A savepoint waits for the next statement too, unless a failed statement has left the transaction refusing all but a rollback, when it's sent now to be refused. */
bool sl_pg_savepoint(SlPgDb *db) {
    if (sl_pg_streaming(db)) return false;
    if (sl_pg_transaction_status(db) == PQTRANS_INERROR) return sl_pg_exec(db, "savepoint sloppy_tx");
    sl_pg_defer(db, "savepoint sloppy_tx");
    return true;
}

/* A savepoint still pending is dropped. Otherwise its release waits for the next statement or the commit, unless the transaction has failed, which the release says
   now. */
bool sl_pg_release(SlPgDb *db) {
    if (sl_pg_streaming(db)) return false;
    if (sl_pg_unpend(db, "savepoint sloppy_tx")) return true;
    if (sl_pg_transaction_status(db) == PQTRANS_INERROR) return sl_pg_exec(db, "release sloppy_tx");
    sl_pg_defer(db, "release sloppy_tx");
    return true;
}

/* Undoes the transaction, or with `nested` the savepoint it's in, and lets go of it. What hasn't reached the server is dropped instead. Failures are ignored: they mean
   the connection is gone, or there's nothing left to undo. A stream that's still going is cancelled, where closing it inside a transaction would read the rest:
   what it did is undone either way. */
void sl_pg_rollback(SlPgDb *db, bool nested) {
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
    if (!db->pending_used) return sl_pg_collect(db, PQsendQueryPrepared(db->conn, name, count, params, db->lengths, db->formats, 0));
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
        /* Cancelled while it was prepared: it isn't run, as nobody will take what it gives. */
        if (db->stopped) return NULL;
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
    /* Cancelled while it waited: there's no one to take the result, and the caller is about to unwind. */
    if (db->stopped) {
        PQclear(res);
        return NULL;
    }
    SlPgRows *rows = malloc(sizeof(SlPgRows));
    rows->result = res;
    return rows;
}

/* A deadline is for the one statement it was set for, however that ends. */
SlPgRows *sl_pg_run(SlPgDb *db, int64_t id, const char *text, const char *expected_columns, int64_t param_count, const char *kinds) {
    db->stopped = false;
    SlPgRows *rows = sl_pg_run_prepared(db, id, text, expected_columns, param_count, kinds);
    db->deadline_ns = 0;
    db->timed_out = false;
    return rows;
}

/* The next statement is cancelled if it isn't over in `ms`. That's timed on this side, so it costs the server nothing. */
void sl_pg_deadline(SlPgDb *db, int64_t ms) { db->deadline_ns = sl_now_ns() + (uint64_t)ms * 1000000ull; }

/* Nothing's sent yet. The `begin`, and the `set local`s that end with the transaction, go in the same round trip as its first statement, so a transaction that runs
   none costs none, and a failure in them is that statement's. */
bool sl_pg_begin(SlPgDb *db, int64_t isolation, bool read_only, int64_t statement_ms, int64_t lock_ms) {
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
void sl_pg_finish(SlPgDb *db) { (void)db; }

void sl_pg_clear(SlPgRows *rows) {
    PQclear(rows->result);
    free(rows);
}

int64_t sl_pg_rows(SlPgRows *rows) { return PQntuples(rows->result); }
int64_t sl_pg_affected(SlPgRows *rows) { return strtoll(PQcmdTuples(rows->result), NULL, 10); }

const char *sl_pg_value(SlPgRows *rows, int64_t row, int64_t column) {
    if (PQgetisnull(rows->result, (int)row, (int)column)) return NULL;
    return PQgetvalue(rows->result, (int)row, (int)column);
}

/* A statement whose rows come a batch at a time, in libpq's chunked mode, so `fetch` is how many are in each. It keeps the connection until it's read to the end or
   closed. 0 if it couldn't start, and the error fields say why. */
static int64_t sl_pg_stream_start(SlPgDb *db, int64_t id, const char *text, const char *expected_columns, int64_t param_count, int64_t fetch) {
    char name[32];
    if (sl_pg_streaming(db) || !sl_pg_prepared(db, id, text, expected_columns, name)) return 0;
    if (db->stopped) return 0;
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
    /* Cancelled while it waited for what was pending: no one will read the rows. */
    if (db->stopped) {
        sl_pg_stream_close(db, db->stream);
        return 0;
    }
    return db->stream;
}

/* A `.timeout` on a stream covers all of it, from here until it's read to the end or closed, and is checked whenever the stream waits for the server. */
int64_t sl_pg_stream(SlPgDb *db, int64_t id, const char *text, const char *expected_columns, int64_t param_count, const char *kinds, int64_t fetch) {
    (void)kinds;
    db->timed_out = db->stopped = false;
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
SlDbReader *sl_pg_stream_reader(SlPgDb *db, int64_t stream) {
    SlDbReader *reader = malloc(sizeof *reader);
    if (!reader) abort();
    *reader = (SlDbReader){stream && db->stream == stream ? db : NULL, stream};
    if (reader->db) db->reader = reader;
    return reader;
}

/* A `DbStream` was dropped before its stream ended: what's left is cancelled and read by the connection's next statement, as that waits. */
void sl_pg_stream_drop(SlPgDb *db, int64_t stream) {
    if (db->stream == stream) db->stream_orphaned = true;
    db->reader = NULL;
}

/* A stream that isn't this connection's any more was ended before it was read to the end: its rows are gone, which reading it says. */
static const char *const SL_PG_STREAM_GONE = "this stream was ended before it was read to the end, as when the pool it's from took its connection back or its transaction "
                                             "was undone, so its rows are gone: read it inside `use` or the transaction";

/* How many rows are in the next batch, 0 once it's over, or -1 if it failed or isn't this connection's stream any more. A stream of 0 is one that's over. */
int64_t sl_pg_stream_next(SlPgDb *db, int64_t stream) {
    if (!stream) return 0;
    if (db->stream != stream) {
        sl_pg_note(db, "SL003", SL_PG_STREAM_GONE, NULL);
        return -1;
    }
    /* Only now, as the batch can be another stream's until here. */
    PQclear(db->batch);
    db->batch = NULL;
    SlPgWait wait = {0};
    /* Everything else gets a turn between batches, whether or not the next is here already. */
    db->stopped = !sl_wait_turn();
    if (db->stopped) sl_pg_begin_cancel(db, &wait);
    const int64_t got = sl_pg_stream_read(db, &wait, false);
    sl_pg_wait_end(db, &wait);
    return got;
}

const char *sl_pg_stream_value(SlPgDb *db, int64_t row, int64_t column) {
    if (PQgetisnull(db->batch, (int)row, (int)column)) return NULL;
    return PQgetvalue(db->batch, (int)row, (int)column);
}

/* Ends stream `stream` if it's still going, or whichever one is if `stream` is 0. Outside a transaction what's left is cancelled. Inside one, a cancel would fail the whole
   transaction, so what's left is read and dropped instead. */
void sl_pg_stream_close(SlPgDb *db, int64_t stream) {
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
    sl_pg_wait_end(db, &wait);
}

bool sl_pg_healthy(SlPgDb *db) { return PQstatus(db->conn) == CONNECTION_OK && !db->stream; }

/* `check()`: one round trip, with `ms` to come back. A connection that's late, or whose task is stopped while it waits, is given up on there and then, so it can't be
   used after a failed check. */
bool sl_pg_check(SlPgDb *db, int64_t ms) {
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
bool sl_pg_ping(SlPgDb *db) { return sl_pg_check(db, 2000); }

/* `db.migrate()`'s record of what each package has applied, in a transaction it has begun. The lock keeps two processes starting at once from both applying
   the same migration, and from racing to create this table, which `if not exists` alone doesn't. */
bool sl_pg_ledger_open(SlPgDb *db) {
    return sl_pg_exec(db, "select pg_advisory_xact_lock(8317145140560489831); "
                          "create table if not exists sloppy_migrations (package text not null, database text not null, number bigint not null, "
                          "checksum text not null, applied_at timestamptz not null default now(), primary key (package, database, number))");
}

/* The checksums of what's been applied, in order, one to a line, or NULL if they couldn't be read. */
const char *sl_pg_ledger_read(SlPgDb *db, const char *package, const char *database) {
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
bool sl_pg_ledger_apply(SlPgDb *db, const char *package, const char *database, int64_t number, const char *checksum, const char *script) {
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
void sl_pg_abandon(SlPgDb *db) {
    PQclear(db->batch);
    db->batch = NULL;
    db->conn = NULL;
}

/* The rest runs for each value, and not for size. */
#pragma clang attribute pop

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

/* Where the next element of the array `sl_pg_array_count` last counted on this thread starts. */
static _Thread_local const char *sl_pg_array_at;

/* How many elements, or -1 for what `sl_pg_array_start` can't read. It also starts `sl_pg_array_next` on this array. */
int64_t sl_pg_array_count(const char *text) {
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
const char *sl_pg_array_next(void) {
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
bool sl_pg_array_end(const char *text) {
    const char *at = sl_pg_array_at;
    return at && at >= text && at[0] == '}' && at[1] == 0;
}

/* An element in array syntax, for sending a list as one parameter. */
const char *sl_pg_array_quote(const char *text) {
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
   faster than text and this side makes without any text at all. Anything else is the array's text. A column's kind says which:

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
void sl_pg_rows_begin(SlPgDb *db, int64_t first, const char *kinds, int64_t count, int64_t at) {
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

void sl_pg_cell_int(SlPgDb *db, int64_t value) {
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

void sl_pg_cell_float(SlPgDb *db, double value) {
    uint64_t bits;
    memcpy(&bits, &value, 8);
    sl_pg_put_be(sl_pg_cell(db), bits, 8);
}

void sl_pg_cell_bool(SlPgDb *db, bool value) {
    SlPgColumn *column = sl_pg_cell(db);
    sl_pg_put32(column, 1);
    sl_pg_put(column, value ? "\1" : "\0", 1);
}

void sl_pg_cell_text(SlPgDb *db, const char *text) {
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

void sl_pg_cell_null(SlPgDb *db) {
    SlPgColumn *column = sl_pg_cell(db);
    column->has_null = true;
    if (column->kind == 't') {
        sl_pg_put(column, "NULL", 4);
    } else {
        sl_pg_put32(column, 0xffffffffu);
    }
}

/* The arrays become the list's parameters. */
void sl_pg_rows_end(SlPgDb *db) {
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
void sl_pg_rows_done(SlPgDb *db) {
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
