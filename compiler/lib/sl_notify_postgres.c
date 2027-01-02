/* What std/notify has in C on PostgreSQL: a connection that only listens. One task owns it, on the thread that opened it, and nothing else touches it. */
#include "sl_notify_postgres.h"
#include "sl_pg_own.h"
#include "tasks.h"
#include <poll.h>

/* The notification last read, until the next wait. A wait and the reads after it have nothing between them that gives way, so one per thread will do. */
static _Thread_local PGnotify *sl_pg_heard;
/* How full the server's queue was when it was last asked, from 0 to 1. */
static _Thread_local double sl_pg_queue_used;

/* The next notification libpq has read, if there's one. What was heard before is freed here and not only where a wait starts: another hub of this thread
   may have heard one while this one was parked. */
static bool sl_pg_hear(PGconn *conn) {
    if (sl_pg_heard) PQfreemem(sl_pg_heard);
    return (sl_pg_heard = PQnotifies(conn)) != NULL;
}

/* Waits for a notification, for at most `ms`. 1 with one to read, 0 if the time ran out or something woke it with `sl_pg_notify_wake`, -1 if the connection
   is gone, and -2 if the task was stopped.

   It never parks before it has looked: what libpq already holds is given first, then what the socket has is read, and only when both are empty does it wait.
   The reactor says when something changes, not what's there, so a wait that started with bytes unread would never end. The caller reads what it's been
   asked to do right before it calls this, and nothing here gives way before the park, which is what makes a wake safe: one sent while this task was running
   is lost, but then the caller has already seen why it was sent. Over TLS it looks again every `SL_PG_LOOK_AGAIN_NS`, as OpenSSL can hold bytes that the
   socket doesn't show. */
int64_t sl_pg_notify_wait(SlPgDb *db, int64_t ms) {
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

const char *sl_pg_notify_channel(void) { return sl_pg_heard ? sl_pg_heard->relname : ""; }
const char *sl_pg_notify_payload(void) { return sl_pg_heard ? sl_pg_heard->extra : ""; }

/* `LISTEN`, or `UNLISTEN`, for each name in `names`, one to a line, as one round trip, so they all take effect at one commit. Each name is quoted, so it's
   the same name `pg_notify` is given as text. It has 10 s, after which the connection is given up on, as a check's is. */
bool sl_pg_listen(SlPgDb *db, const char *names, bool on) {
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
int64_t sl_pg_listening(SlPgDb *db, int64_t ms) {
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

double sl_pg_notify_queue(void) { return sl_pg_queue_used; }

/* Where the task that owns `db` parks, for `sl_pg_notify_wake`: this thread, the socket, and which registering of it this is. They're plain numbers, so
   they can be kept where any thread reads them. The socket stays registered from here until `sl_pg_notify_leave`, as the driver's own waits are each a
   registering of their own. */
int64_t sl_pg_notify_thread(void) { return (int64_t)(intptr_t)sl_fd_thread(); }
int64_t sl_pg_notify_fd(SlPgDb *db) { return db->conn ? PQsocket(db->conn) : -1; }
int64_t sl_pg_notify_epoch(SlPgDb *db) {
    const int fd = (int)sl_pg_notify_fd(db);
    if (fd < 0) return 0;
    sl_fd_register(fd);
    return (int64_t)sl_fd_epoch(fd);
}

/* Before the connection is closed. */
void sl_pg_notify_leave(SlPgDb *db) {
    const int fd = (int)sl_pg_notify_fd(db);
    if (fd >= 0) sl_fd_forget(fd);
}

/* From any thread: a task parked in `sl_pg_notify_wait` on that socket returns 0. It keeps nothing for later, so one that isn't parked there hears nothing. */
void sl_pg_notify_wake(int64_t thread, int64_t fd, int64_t epoch) {
    if (thread && fd >= 0 && epoch) sl_fd_wake((void *)(intptr_t)thread, (int)fd, false, (uint64_t)epoch);
}

int64_t sl_pg_notify_pid(void) { return (int64_t)getpid(); }
