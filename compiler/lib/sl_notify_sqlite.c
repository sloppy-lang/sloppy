/* What std/notify has in C on SQLite. */
#include "sl_notify_sqlite.h"
#include "sl_sqlite_own.h"
#include "tasks.h"
#include <pthread.h>

/* What one connection's open transaction has published, in order, each a channel, a 0, a payload and a 0. It's kept here by the connection's address, as the
   driver knows nothing of it. `slots` finds one that's the same as another without reading them all: each is 0 or one more than where a note is in `notes`,
   found from the note's hash, and there are always at least twice as many as notes. Nothing's left here once the outermost transaction has ended. */
typedef struct SlSqlitePending {
    void *db;
    char **notes;
    size_t *sizes;
    uint64_t *hashes;
    int64_t *slots;
    int64_t count, room, slot_room;
    struct SlSqlitePending *next;
} SlSqlitePending;

static pthread_mutex_t sl_sqlite_notify_lock = PTHREAD_MUTEX_INITIALIZER;
static SlSqlitePending *sl_sqlite_pending;

/* A hub's place on the process's bus: a channel of notes, which any thread puts into and the hub's task waits on. A NULL in it is only a wake. `lost` says a
   note didn't fit, or the task that committed it was stopped before it could hand it over. */
typedef struct SlSqlitePort {
    int64_t id;
    pid_t pid;
    SlChan *notes;
    bool lost;
    struct SlSqlitePort *next;
} SlSqlitePort;

#define SL_SQLITE_PORT_ROOM 16384

static SlSqlitePort *sl_sqlite_ports;
static int64_t sl_sqlite_port_ids;
static _Thread_local char *sl_sqlite_heard;

static void sl_sqlite_port_drop(SlObj *o) {
    char *note;
    while (sl_chan_pop((SlChan *)o, &note)) free(note);
}

/* Hands a copy of `note` to each hub of this process. It doesn't wait, so it can run where a transaction has just committed. It's a task that calls it, as
   a channel is a task's to put into. */
static void sl_sqlite_notify_post(const char *note, size_t size) {
    const pid_t pid = getpid();
    pthread_mutex_lock(&sl_sqlite_notify_lock);
    for (SlSqlitePort *port = sl_sqlite_ports; port; port = port->next) {
        if (port->pid != pid) continue;
        char *copy = malloc(size);
        if (!copy) abort();
        memcpy(copy, note, size);
        if (!sl_chan_try_send(port->notes, &copy)) {
            free(copy);
            port->lost = true;
        }
    }
    pthread_mutex_unlock(&sl_sqlite_notify_lock);
}

/* A new place on the bus, for a hub, and its number. What's published from now on waits in it. */
int64_t sl_sqlite_notify_join(void) {
    SlSqlitePort *port = calloc(1, sizeof *port);
    if (!port) abort();
    port->pid = getpid();
    port->notes = sl_chan_new(SL_SQLITE_PORT_ROOM, sizeof(char *), sl_sqlite_port_drop);
    /* Nothing else has seen it yet, so an ordinary write will do, as `sl_share_add` says. From here on any thread can put into it. A simulated test has
       one thread, and its clock stands still while a task waits on a shared channel, which a hub always would. */
#ifndef SL_SIM
    port->notes->h.flags |= SL_SHARED;
#endif
    pthread_mutex_lock(&sl_sqlite_notify_lock);
    port->id = ++sl_sqlite_port_ids;
    port->next = sl_sqlite_ports;
    sl_sqlite_ports = port;
    pthread_mutex_unlock(&sl_sqlite_notify_lock);
    return port->id;
}

static SlSqlitePort *sl_sqlite_port(int64_t id) {
    for (SlSqlitePort *port = sl_sqlite_ports; port; port = port->next) {
        if (port->id == id && port->pid == getpid()) return port;
    }
    return NULL;
}

/* The hub is done with it. Its own task calls this, so nothing is waiting on the channel. */
void sl_sqlite_notify_leave(int64_t id) {
    pthread_mutex_lock(&sl_sqlite_notify_lock);
    SlSqlitePort *found = NULL;
    for (SlSqlitePort **at = &sl_sqlite_ports; *at; at = &(*at)->next) {
        if ((*at)->id != id || (*at)->pid != getpid()) continue;
        found = *at;
        *at = found->next;
        break;
    }
    pthread_mutex_unlock(&sl_sqlite_notify_lock);
    if (!found) return;
    sl_release(&found->notes->h);
    free(found);
    free(sl_sqlite_heard);
    sl_sqlite_heard = NULL;
}

/* Waits for a note, for at most `ms`. 1 with one to read, 0 if the time ran out or `sl_sqlite_notify_nudge` woke it, 3 if some were lost since it was last
   asked, and -2 if the task was stopped. */
int64_t sl_sqlite_notify_wait(int64_t id, int64_t ms) {
    free(sl_sqlite_heard);
    sl_sqlite_heard = NULL;
    pthread_mutex_lock(&sl_sqlite_notify_lock);
    SlSqlitePort *port = sl_sqlite_port(id);
    const bool lost = port && port->lost;
    if (port) port->lost = false;
    SlChan *notes = port ? port->notes : NULL;
    pthread_mutex_unlock(&sl_sqlite_notify_lock);
    if (!notes) return -2;
    if (lost) return 3;
    char *note = NULL;
    if (!sl_chan_recv_within(notes, &note, ms <= 0 ? 0 : ms > INT64_MAX / 1000000 ? INT64_MAX : ms * 1000000)) return sl_unwinding ? -2 : 0;
    if (!note) return 0;
    /* Another hub of this thread may have heard one while this was parked. */
    free(sl_sqlite_heard);
    sl_sqlite_heard = note;
    return 1;
}

const char *sl_sqlite_notify_channel(void) { return sl_sqlite_heard ? sl_sqlite_heard : ""; }
const char *sl_sqlite_notify_payload(void) { return sl_sqlite_heard ? sl_sqlite_heard + strlen(sl_sqlite_heard) + 1 : ""; }

/* From any thread: the hub waiting in `sl_sqlite_notify_wait` returns 0. A channel that's full needs no wake, as its hub has notes to come back for. */
void sl_sqlite_notify_nudge(int64_t id) {
    pthread_mutex_lock(&sl_sqlite_notify_lock);
    SlSqlitePort *port = sl_sqlite_port(id);
    char *none = NULL;
    if (port) (void)sl_chan_try_send(port->notes, &none);
    pthread_mutex_unlock(&sl_sqlite_notify_lock);
}

int64_t sl_sqlite_notify_pid(void) { return (int64_t)getpid(); }

/* `db`'s list, or NULL. Called with the lock held. */
static SlSqlitePending *sl_sqlite_pending_of(void *db) {
    for (SlSqlitePending *p = sl_sqlite_pending; p; p = p->next) {
        if (p->db == db) return p;
    }
    return NULL;
}

static uint64_t sl_sqlite_note_hash(const char *note, size_t size) {
    uint64_t hash = 1469598103934665603ull;
    for (size_t i = 0; i < size; i++) hash = (hash ^ (unsigned char)note[i]) * 1099511628211ull;
    return hash;
}

/* Where in `slots` the note at `index` is, or with -1 one the same as `note`, or the empty slot where the search for either ended. */
static int64_t sl_sqlite_pending_slot(const SlSqlitePending *p, int64_t index, const char *note, size_t size, uint64_t hash) {
    int64_t at = (int64_t)(hash & (uint64_t)(p->slot_room - 1));
    for (;; at = (at + 1) & (p->slot_room - 1)) {
        const int64_t held = p->slots[at] - 1;
        if (held < 0 || held == index) return at;
        if (index < 0 && p->hashes[held] == hash && p->sizes[held] == size && memcmp(p->notes[held], note, size) == 0) return at;
    }
}

/* Room for one more note, and twice that in `slots`, which are filled again in the order the notes came. */
static void sl_sqlite_pending_grow(SlSqlitePending *p) {
    if (p->count < p->room) return;
    p->room = p->room ? p->room * 2 : 8;
    p->slot_room = p->room * 2;
    p->notes = realloc(p->notes, (size_t)p->room * sizeof *p->notes);
    p->sizes = realloc(p->sizes, (size_t)p->room * sizeof *p->sizes);
    p->hashes = realloc(p->hashes, (size_t)p->room * sizeof *p->hashes);
    free(p->slots);
    p->slots = calloc((size_t)p->slot_room, sizeof *p->slots);
    if (!p->notes || !p->sizes || !p->hashes || !p->slots) abort();
    for (int64_t i = 0; i < p->count; i++) p->slots[sl_sqlite_pending_slot(p, i, NULL, 0, p->hashes[i])] = i + 1;
}

/* Takes the list out of the lists, and frees it but for its notes. Called with the lock held. */
static void sl_sqlite_pending_free(SlSqlitePending *p) {
    for (SlSqlitePending **at = &sl_sqlite_pending; *at; at = &(*at)->next) {
        if (*at != p) continue;
        *at = p->next;
        break;
    }
    free(p->notes);
    free(p->sizes);
    free(p->hashes);
    free(p->slots);
    free(p);
}

/* Takes out what `db`'s list has from `mark` on, and the list with it once it's empty. The newest goes first: nothing was put in after it, so no other
   note's place in `slots` was found by passing over its own, and that can be emptied. Called with the lock held. */
static void sl_sqlite_pending_cut(SlSqlitePending *p, int64_t mark) {
    while (p->count > mark) {
        const int64_t last = p->count - 1;
        p->slots[sl_sqlite_pending_slot(p, last, NULL, 0, p->hashes[last])] = 0;
        free(p->notes[last]);
        p->count = last;
    }
    if (p->count == 0) sl_sqlite_pending_free(p);
}

/* SQLite calls this when a transaction is rolled back, whoever began it and however it ended, a connection closing among them: what it published goes
   with it. It can run on the thread a commit waits for the disk on, so it touches nothing a task has. */
static void sl_sqlite_notify_undone(void *db) {
    pthread_mutex_lock(&sl_sqlite_notify_lock);
    SlSqlitePending *p = sl_sqlite_pending_of(db);
    if (p) sl_sqlite_pending_cut(p, 0);
    pthread_mutex_unlock(&sl_sqlite_notify_lock);
}

/* The transaction has committed: everything waiting is handed over, in the order it was published. */
void sl_sqlite_notify_flush(SlSqliteDb *db) {
    pthread_mutex_lock(&sl_sqlite_notify_lock);
    SlSqlitePending *p = sl_sqlite_pending_of(db);
    char **notes = p ? p->notes : NULL;
    size_t *sizes = p ? p->sizes : NULL;
    const int64_t count = p ? p->count : 0;
    if (p) {
        p->notes = NULL;
        p->sizes = NULL;
        sl_sqlite_pending_free(p);
    }
    pthread_mutex_unlock(&sl_sqlite_notify_lock);
    for (int64_t i = 0; i < count; i++) {
        sl_sqlite_notify_post(notes[i], sizes[i]);
        free(notes[i]);
    }
    free(notes);
    free(sizes);
}

/* SQLite calls this as each statement on the connection ends. With notes waiting and no transaction open, that statement was the commit, since a rollback
   would have taken them, so this is where a transaction begun by hand, as text through `import std/dynamicsql`, hands its notes over. A commit to a
   file ends on the thread that waits for the disk, which can't put into a channel, so `sl_sqlite_notify_flush` follows it on its task: `db.transaction`
   calls it, and `sl_sqlite_notify_came_back` does after a commit by hand. */
static int sl_sqlite_notify_ended(unsigned kind, void *arg, void *statement, void *elapsed) {
    (void)kind;
    (void)statement;
    (void)elapsed;
    SlSqliteDb *db = arg;
    if (!sqlite3_get_autocommit(db->conn)) return 0;
    if (db->away) return 0;
    sl_sqlite_notify_flush(db);
    return 0;
}

static void sl_sqlite_notify_came_back(SlSqliteDb *db) {
    if (sqlite3_get_autocommit(db->conn)) sl_sqlite_notify_flush(db);
}

/* `publish`: outside a transaction the statement is its own commit, so it's handed over now. Inside one it waits for the commit, and one the same as
   another the transaction has waiting is left out, as PostgreSQL folds them. The first in a transaction asks SQLite to say how the transaction ends.
   False is a `Db` that's been closed, which is the caller's to panic about: a library's call isn't checked for one as a program's is. */
bool sl_sqlite_notify_publish(SlSqliteDb *db, const char *channel, const char *payload) {
    if (!db) return false;
    const size_t named = strlen(channel) + 1, size = named + strlen(payload) + 1;
    char *note = malloc(size);
    if (!note) abort();
    memcpy(note, channel, named);
    memcpy(note + named, payload, size - named);
    if (sqlite3_get_autocommit(db->conn)) {
        sl_sqlite_notify_post(note, size);
        free(note);
        return true;
    }
    const uint64_t hash = sl_sqlite_note_hash(note, size);
    pthread_mutex_lock(&sl_sqlite_notify_lock);
    SlSqlitePending *p = sl_sqlite_pending_of(db);
    if (!p) {
        /* Not under the lock, as SQLite takes the connection's own, which it holds when it calls back. Only this task has the connection. */
        pthread_mutex_unlock(&sl_sqlite_notify_lock);
        sqlite3_rollback_hook(db->conn, sl_sqlite_notify_undone, db);
        sqlite3_trace_v2(db->conn, SQLITE_TRACE_PROFILE, sl_sqlite_notify_ended, db);
        db->came_back = sl_sqlite_notify_came_back;
        p = calloc(1, sizeof *p);
        if (!p) abort();
        p->db = db;
        pthread_mutex_lock(&sl_sqlite_notify_lock);
        p->next = sl_sqlite_pending;
        sl_sqlite_pending = p;
    }
    sl_sqlite_pending_grow(p);
    const int64_t at = sl_sqlite_pending_slot(p, -1, note, size, hash);
    if (p->slots[at]) {
        free(note);
    } else {
        p->slots[at] = p->count + 1;
        p->notes[p->count] = note;
        p->sizes[p->count] = size;
        p->hashes[p->count++] = hash;
    }
    pthread_mutex_unlock(&sl_sqlite_notify_lock);
    return true;
}

/* How many are waiting, which is where a savepoint that's rolled back cuts the list back to. */
int64_t sl_sqlite_notify_mark(SlSqliteDb *db) {
    pthread_mutex_lock(&sl_sqlite_notify_lock);
    SlSqlitePending *p = sl_sqlite_pending_of(db);
    const int64_t count = p ? p->count : 0;
    pthread_mutex_unlock(&sl_sqlite_notify_lock);
    return count;
}

/* A savepoint was undone, which SQLite doesn't say: what was published since `mark` goes with it. */
void sl_sqlite_notify_cut(SlSqliteDb *db, int64_t mark) {
    pthread_mutex_lock(&sl_sqlite_notify_lock);
    SlSqlitePending *p = sl_sqlite_pending_of(db);
    if (p) sl_sqlite_pending_cut(p, mark < 0 ? 0 : mark);
    pthread_mutex_unlock(&sl_sqlite_notify_lock);
}
