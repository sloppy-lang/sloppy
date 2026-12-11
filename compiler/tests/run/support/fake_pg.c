#define _GNU_SOURCE
#include "fake_pg.h"
#include <arpa/inet.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

/* A socket on 127.0.0.1 with a port of its own, listening with `backlog` unless that's -1. Its sockets stay open until the program ends. */
static int64_t fake_pg_bound(int backlog, int *fd) {
    struct sockaddr_in at = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    socklen_t size = sizeof at;
    *fd = socket(AF_INET, SOCK_STREAM, 0);
    if (*fd < 0 || bind(*fd, (struct sockaddr *)&at, size) != 0 || getsockname(*fd, (struct sockaddr *)&at, &size) != 0) abort();
    if (backlog >= 0 && listen(*fd, backlog) != 0) abort();
    return ntohs(at.sin_port);
}

int64_t fake_pg_silent(void) {
    int fd;
    return fake_pg_bound(16, &fd);
}

/* A backlog of 0 holds one connection that hasn't been accepted, and this is it. Linux drops the next one's SYN, and the client sends it again and again, for
   as long as it would to a host that's gone. */
int64_t fake_pg_gone(void) {
    int fd;
    const int64_t port = fake_pg_bound(0, &fd);
    struct sockaddr_in at = {.sin_family = AF_INET, .sin_port = htons((uint16_t)port), .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    const int filler = socket(AF_INET, SOCK_STREAM, 0);
    if (filler < 0 || connect(filler, (struct sockaddr *)&at, sizeof at) != 0) abort();
    return port;
}

int64_t fake_pg_refusing(void) {
    int fd;
    const int64_t port = fake_pg_bound(-1, &fd);
    close(fd);
    return port;
}

static char fake_pg_encoding[64];
static _Atomic int64_t fake_pg_generation, fake_pg_slow_runs, fake_pg_cancels;
static _Atomic bool fake_pg_quiet;

const char *fake_pg_client_encoding(void) { return fake_pg_encoding; }

/* The parameters of the last statement run that writes `text_array`, as they came, each one's text or (null), with ` | ` between. */
static char fake_pg_written[4096];
static pthread_mutex_t fake_pg_written_lock = PTHREAD_MUTEX_INITIALIZER;
const char *fake_pg_last_written(void) {
    static _Thread_local char copy[sizeof fake_pg_written];
    pthread_mutex_lock(&fake_pg_written_lock);
    memcpy(copy, fake_pg_written, sizeof copy);
    pthread_mutex_unlock(&fake_pg_written_lock);
    return copy;
}

/* What a `select` from `pg_constraint` gives, a row a line. */
static char fake_pg_constraints[4096];
static pthread_mutex_t fake_pg_constraints_lock = PTHREAD_MUTEX_INITIALIZER;
void fake_pg_set_constraints(const char *rows) {
    pthread_mutex_lock(&fake_pg_constraints_lock);
    snprintf(fake_pg_constraints, sizeof fake_pg_constraints, "%s", rows);
    pthread_mutex_unlock(&fake_pg_constraints_lock);
}

int64_t fake_pg_slow_ran(void) { return atomic_load(&fake_pg_slow_runs); }
int64_t fake_pg_cancelled(void) { return atomic_load(&fake_pg_cancels); }
void fake_pg_stop_answering(void) { atomic_store(&fake_pg_quiet, true); }

static bool fake_pg_read(int fd, void *into, size_t size) {
    for (size_t got = 0; got < size;) {
        const ssize_t n = read(fd, (char *)into + got, size - got);
        if (n <= 0) return false;
        got += (size_t)n;
    }
    return true;
}

static uint32_t fake_pg_be32(const unsigned char *at) { return (uint32_t)at[0] << 24 | (uint32_t)at[1] << 16 | (uint32_t)at[2] << 8 | at[3]; }

/* A message: its type, then its length, which counts itself, then what's in it. */
static void fake_pg_send(int fd, char type, const void *body, size_t size) {
    unsigned char head[5] = {(unsigned char)type, (unsigned char)((size + 4) >> 24), (unsigned char)((size + 4) >> 16), (unsigned char)((size + 4) >> 8), (unsigned char)(size + 4)};
    if (write(fd, head, 5) != 5 || (size && write(fd, body, size) != (ssize_t)size)) return;
}

static void fake_pg_text(int fd, char type, const char *text) { fake_pg_send(fd, type, text, strlen(text) + 1); }

typedef struct FakePgStatement {
    char name[64];
    char *text;
    int64_t generation; /* what `alter table`s there had been when it was prepared */
} FakePgStatement;

typedef struct FakePgSession {
    int fd;
    bool in_transaction, failed, skipping;
    FakePgStatement statements[64];
    FakePgStatement *bound; /* the statement of the portal being run */
} FakePgSession;

static void fake_pg_ready(FakePgSession *s) { fake_pg_send(s->fd, 'Z', s->failed ? "E" : s->in_transaction ? "T" : "I", 1); }

static void fake_pg_error(FakePgSession *s, const char *state, const char *message) {
    char body[512];
    const int n = snprintf(body, sizeof body, "SERROR%cVERROR%cC%s%cM%s%c", 0, 0, state, 0, message, 0);
    fake_pg_send(s->fd, 'E', body, (size_t)n + 1);
    if (s->in_transaction) s->failed = true;
}

/* The same for a constraint broken, which says the constraint's name. */
static void fake_pg_violation(FakePgSession *s, const char *state, const char *message, const char *constraint) {
    char body[512];
    const int n = snprintf(body, sizeof body, "SERROR%cVERROR%cC%s%cM%s%cn%s%c", 0, 0, state, 0, message, 0, constraint, 0);
    fake_pg_send(s->fd, 'E', body, (size_t)n + 1);
    if (s->in_transaction) s->failed = true;
}

static bool fake_pg_says(const char *text, const char *word) { return strcasestr(text, word) != NULL; }

/* Where a `select` starts, after any spaces, or NULL if it isn't one. */
static const char *fake_pg_select(const char *text) {
    text += strspn(text, " \n\t");
    return strncasecmp(text, "select ", 7) == 0 ? text : NULL;
}

/* The one column a `select` has, by the name after `select`, as text. */
static void fake_pg_columns(int fd, const char *text) {
    const char *name = fake_pg_select(text) + 7;
    const size_t length = strcspn(name, " ,");
    unsigned char body[128] = {0, 1};
    memcpy(body + 2, name, length < 64 ? length : 64);
    size_t at = 2 + (length < 64 ? length : 64);
    body[at++] = 0;
    const unsigned char rest[18] = {0, 0, 0, 0, 0, 0, 0, 0, 0, 25, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0, 0};
    memcpy(body + at, rest, sizeof rest);
    fake_pg_send(fd, 'T', body, at + sizeof rest);
}

static void fake_pg_row(int fd, const char *value) {
    const size_t length = strlen(value);
    unsigned char *body = malloc(length + 6);
    if (!body) abort();
    body[0] = 0;
    body[1] = 1;
    body[2] = (unsigned char)(length >> 24);
    body[3] = (unsigned char)(length >> 16);
    body[4] = (unsigned char)(length >> 8);
    body[5] = (unsigned char)length;
    memcpy(body + 6, value, length);
    fake_pg_send(fd, 'D', body, length + 6);
    free(body);
}

/* What a `select` gives: `{1,...,50000}` for `big_array`, and to 200000 for `huge_array`, `{1,NULL,3}` for `null_array` and `stated_array`, text with a NULL, the word `NULL`, an empty
   string, a space, a quote and a backslash for `text_array`, `{}` for `empty_array`, one that starts at 0 for `shifted_array`, two of two dimensions
   for `grid_array`, nothing from `sloppy_migrations`, what fake_pg_set_constraints said from `pg_constraint`, and otherwise the rows 1 and 2. */
static void fake_pg_rows(int fd, const char *text) {
    if (fake_pg_says(text, "sloppy_migrations")) {
        fake_pg_text(fd, 'C', "SELECT 0");
    } else if (fake_pg_says(text, "pg_constraint")) {
        char rows[sizeof fake_pg_constraints], *at = rows, *line;
        pthread_mutex_lock(&fake_pg_constraints_lock);
        memcpy(rows, fake_pg_constraints, sizeof rows);
        pthread_mutex_unlock(&fake_pg_constraints_lock);
        int count = 0;
        while ((line = strsep(&at, "\n"))) {
            if (*line) fake_pg_row(fd, line), count++;
        }
        char done[32];
        snprintf(done, sizeof done, "SELECT %d", count);
        fake_pg_text(fd, 'C', done);
    } else if (fake_pg_says(text, "big_array") || fake_pg_says(text, "huge_array")) {
        const int n = fake_pg_says(text, "huge_array") ? 200000 : 50000;
        char *array = malloc((size_t)n * 8 + 3), *at = array;
        if (!array) abort();
        *at++ = '{';
        for (int i = 1; i <= n; i++) at += sprintf(at, "%s%d", i > 1 ? "," : "", i);
        *at++ = '}';
        *at = 0;
        fake_pg_row(fd, array);
        free(array);
        fake_pg_text(fd, 'C', "SELECT 1");
    } else if (fake_pg_says(text, "null_array") || fake_pg_says(text, "stated_array")) {
        fake_pg_row(fd, "{1,NULL,3}");
        fake_pg_text(fd, 'C', "SELECT 1");
    } else if (fake_pg_says(text, "text_array")) {
        fake_pg_row(fd, "{a,\"NULL\",NULL,\"\",\"b c\",\"x\\\"y\",\"back\\\\slash\"}");
        fake_pg_text(fd, 'C', "SELECT 1");
    } else if (fake_pg_says(text, "empty_array")) {
        fake_pg_row(fd, "{}");
        fake_pg_text(fd, 'C', "SELECT 1");
    } else if (fake_pg_says(text, "shifted_array")) {
        fake_pg_row(fd, "[0:2]={7,8,9}");
        fake_pg_text(fd, 'C', "SELECT 1");
    } else if (fake_pg_says(text, "grid_array")) {
        fake_pg_row(fd, "{{1,2},{3,4}}");
        fake_pg_row(fd, "[1:2][1:1]={{1},{2}}");
        fake_pg_text(fd, 'C', "SELECT 2");
    } else {
        fake_pg_row(fd, "1");
        fake_pg_row(fd, "2");
        fake_pg_text(fd, 'C', "SELECT 2");
    }
}

/* What a statement does to the transaction, and to the schema, as it's run. */
static void fake_pg_effects(FakePgSession *s, const char *text) {
    if (fake_pg_says(text, "begin")) s->in_transaction = true;
    if (fake_pg_says(text, "rollback") || fake_pg_says(text, "commit")) s->in_transaction = s->failed = false;
    if (fake_pg_says(text, "alter table")) atomic_fetch_add(&fake_pg_generation, 1);
}

static void fake_pg_query(FakePgSession *s, const char *text) {
    if (atomic_load(&fake_pg_quiet)) return;
    fake_pg_effects(s, text);
    if (fake_pg_says(text, "from stdin")) {
        const unsigned char copy[3] = {0, 0, 0};
        fake_pg_send(s->fd, 'G', copy, sizeof copy);
        for (;;) {
            unsigned char head[5];
            if (!fake_pg_read(s->fd, head, 5)) return;
            const uint32_t size = fake_pg_be32(head + 1) - 4;
            char *body = calloc(1, size + 1);
            if (!body || !fake_pg_read(s->fd, body, size)) return free(body);
            if (head[0] == 'c') {
                fake_pg_text(s->fd, 'C', "COPY 0");
            } else if (head[0] == 'f') {
                char message[300];
                snprintf(message, sizeof message, "COPY from stdin failed: %s", body);
                fake_pg_error(s, "57014", message);
            }
            free(body);
            if (head[0] == 'c' || head[0] == 'f') break;
        }
    } else if (fake_pg_select(text)) {
        fake_pg_columns(s->fd, text);
        fake_pg_rows(s->fd, text);
    } else {
        fake_pg_text(s->fd, 'C', "DONE");
    }
    fake_pg_ready(s);
}

static FakePgStatement *fake_pg_named(FakePgSession *s, const char *name, bool making) {
    FakePgStatement *free_one = NULL;
    for (int i = 0; i < 64; i++) {
        if (s->statements[i].text && strcmp(s->statements[i].name, name) == 0) return &s->statements[i];
        if (!s->statements[i].text && !free_one) free_one = &s->statements[i];
    }
    if (!making || !free_one) return NULL;
    snprintf(free_one->name, sizeof free_one->name, "%s", name);
    return free_one;
}

/* A Bind's parameters, after its portal's and statement's names: how many formats and which, then each value's length and bytes. */
static void fake_pg_note_written(const unsigned char *at, const unsigned char *end) {
    char out[sizeof fake_pg_written] = {0};
    size_t used = 0;
    if (end - at < 2) return;
    const int formats = at[0] << 8 | at[1];
    at += 2 + 2 * formats;
    if (end - at < 2) return;
    const int count = at[0] << 8 | at[1];
    at += 2;
    for (int i = 0; i < count && end - at >= 4; i++) {
        const int32_t length = (int32_t)fake_pg_be32(at);
        at += 4;
        const char *shown = length < 0 ? "(null)" : NULL;
        const int n = length < 0 ? 6 : length;
        if (length > end - at) return;
        used += (size_t)snprintf(out + used, sizeof out - used, "%s%.*s", i > 0 ? " | " : "", n, shown ? shown : (const char *)at);
        if (used >= sizeof out) used = sizeof out - 1;
        if (length > 0) at += length;
    }
    pthread_mutex_lock(&fake_pg_written_lock);
    memcpy(fake_pg_written, out, sizeof out);
    pthread_mutex_unlock(&fake_pg_written_lock);
}

/* The extended protocol, a message at a time. After a failure, what comes before the next Sync is skipped, as a server does. */
static void fake_pg_extended(FakePgSession *s, char type, char *body, size_t size) {
    if (s->skipping && type != 'S') return;
    switch (type) {
    case 'P': {
        const char *text = body + strlen(body) + 1;
        if (fake_pg_says(text, "slow_prepare")) usleep(300000);
        FakePgStatement *st = fake_pg_named(s, body, true);
        if (!st) abort();
        free(st->text);
        st->text = strdup(text);
        st->generation = atomic_load(&fake_pg_generation);
        fake_pg_send(s->fd, '1', NULL, 0);
        break;
    }
    case 'B': {
        const char *name = body + strlen(body) + 1;
        s->bound = fake_pg_named(s, name, false);
        if (s->bound && fake_pg_says(s->bound->text, "text_array") && !fake_pg_select(s->bound->text)) {
            fake_pg_note_written((const unsigned char *)name + strlen(name) + 1, (const unsigned char *)body + size);
        }
        fake_pg_send(s->fd, '2', NULL, 0);
        break;
    }
    case 'D': {
        FakePgStatement *st = body[0] == 'S' ? fake_pg_named(s, body + 1, false) : s->bound;
        if (body[0] == 'S') {
            const unsigned char none[2] = {0, 0};
            fake_pg_send(s->fd, 't', none, 2);
        }
        if (st && fake_pg_select(st->text)) {
            fake_pg_columns(s->fd, st->text);
        } else {
            fake_pg_send(s->fd, 'n', NULL, 0);
        }
        break;
    }
    case 'E': {
        FakePgStatement *st = s->bound;
        if (!st) break;
        /* Prepared before a table it reads was changed, as PostgreSQL says when the columns it gives would change. */
        if (fake_pg_says(st->text, "plan_changes") && st->generation != atomic_load(&fake_pg_generation)) {
            fake_pg_error(s, "0A000", "cached plan must not change result type");
            s->skipping = true;
            break;
        }
        if (fake_pg_says(st->text, "slow_prepare")) atomic_fetch_add(&fake_pg_slow_runs, 1);
        /* A delete from `restricted` breaks a foreign key with `on delete restrict`, as PostgreSQL 18 is said to answer it. */
        if (fake_pg_says(st->text, "delete from restricted")) {
            fake_pg_violation(s, "23001", "update or delete on table \"restricted\" violates RESTRICT setting of foreign key constraint \"holds_r_fkey\" on table \"holds\"", "holds_r_fkey");
            s->skipping = true;
            break;
        }
        fake_pg_effects(s, st->text);
        if (fake_pg_select(st->text)) {
            fake_pg_rows(s->fd, st->text);
        } else {
            fake_pg_text(s->fd, 'C', "DONE");
        }
        break;
    }
    case 'C': {
        FakePgStatement *st = body[0] == 'S' ? fake_pg_named(s, body + 1, false) : NULL;
        if (st) {
            free(st->text);
            st->text = NULL;
        }
        fake_pg_send(s->fd, '3', NULL, 0);
        break;
    }
    case 'S':
        s->skipping = false;
        fake_pg_ready(s);
        break;
    }
}

static void *fake_pg_session(void *arg) {
    const int fd = (int)(intptr_t)arg;
    FakePgSession *s = calloc(1, sizeof *s);
    if (!s) abort();
    s->fd = fd;
    /* SSL and GSS are asked for first, and refused, and then the startup packet says who's connecting. A cancel is a connection of its own. */
    for (;;) {
        unsigned char head[8];
        if (!fake_pg_read(fd, head, 8)) goto done;
        const uint32_t size = fake_pg_be32(head), code = fake_pg_be32(head + 4);
        if (code == 80877103 || code == 80877104) {
            if (write(fd, "N", 1) != 1) goto done;
            continue;
        }
        char *params = calloc(1, size);
        if (!params || !fake_pg_read(fd, params, size - 8)) {
            free(params);
            goto done;
        }
        if (code == 80877102) {
            atomic_fetch_add(&fake_pg_cancels, 1);
            free(params);
            goto done;
        }
        fake_pg_encoding[0] = 0;
        for (char *at = params; *at; at += strlen(at) + 1) {
            const char *value = at + strlen(at) + 1;
            if (strcmp(at, "client_encoding") == 0) snprintf(fake_pg_encoding, sizeof fake_pg_encoding, "%s", value);
            at = (char *)value;
        }
        free(params);
        break;
    }
    const unsigned char ok[4] = {0, 0, 0, 0}, key[8] = {0, 0, 0, 1, 0, 0, 0, 2};
    fake_pg_send(fd, 'R', ok, 4);
    const char *const settings[] = {"server_version", "17.0", "client_encoding", "UTF8", "standard_conforming_strings", "on", "integer_datetimes", "on", "DateStyle", "ISO, MDY", "TimeZone", "UTC"};
    for (size_t i = 0; i < sizeof settings / sizeof *settings; i += 2) {
        char body[64];
        const int n = snprintf(body, sizeof body, "%s%c%s", settings[i], 0, settings[i + 1]);
        fake_pg_send(fd, 'S', body, (size_t)n + 1);
    }
    fake_pg_send(fd, 'K', key, 8);
    fake_pg_ready(s);
    for (;;) {
        unsigned char head[5];
        if (!fake_pg_read(fd, head, 5)) break;
        const uint32_t size = fake_pg_be32(head + 1) - 4;
        char *body = calloc(1, size + 1);
        if (!body || !fake_pg_read(fd, body, size)) {
            free(body);
            break;
        }
        if (head[0] == 'X') {
            free(body);
            break;
        }
        if (head[0] == 'Q') {
            fake_pg_query(s, body);
        } else {
            fake_pg_extended(s, (char)head[0], body, size);
        }
        free(body);
    }
done:
    for (int i = 0; i < 64; i++) free(s->statements[i].text);
    free(s);
    close(fd);
    return NULL;
}

static void *fake_pg_serving(void *arg) {
    const int listener = (int)(intptr_t)arg;
    for (;;) {
        const int fd = accept(listener, NULL, NULL);
        if (fd < 0) return NULL;
        pthread_t thread;
        if (pthread_create(&thread, NULL, fake_pg_session, (void *)(intptr_t)fd) != 0) abort();
        pthread_detach(thread);
    }
}

int64_t fake_pg_serve(void) {
    int fd;
    const int64_t port = fake_pg_bound(16, &fd);
    pthread_t thread;
    if (pthread_create(&thread, NULL, fake_pg_serving, (void *)(intptr_t)fd) != 0) abort();
    pthread_detach(thread);
    return port;
}
