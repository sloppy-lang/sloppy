/*
 * TLS for `import std/net`, on OpenSSL. Only a program that reaches `net.systemCerts` or `net.caFile` builds this and links libssl. The OpenSSL work is tls_client.h's,
 * shared with `fetch` with the loading of what to trust, and this is what's net's own: the table sl_net.c calls through.
 */
#include "tls_client.h"

#include "sl_net.h"

#include <pthread.h>

static bool trust_ready(int64_t config, uint64_t deadline, char *why, size_t room, SlFdWait *waited) {
    return tls_trust_ready(config, "net.caFile", deadline, why, room, waited);
}

static void *session_open(int64_t config, int fd, const char *host, bool host_is_ip, char *why, size_t room) {
    return tls_session_open(tls_trusts[config - 1].context, fd, host, host_is_ip, NULL, 0, why, room);
}

_Static_assert((int)TLS_DONE == SL_NET_TLS_DONE && (int)TLS_WANT_READ == SL_NET_TLS_WANT_READ && (int)TLS_WANT_WRITE == SL_NET_TLS_WANT_WRITE, "net's TLS answers are tls_client.h's");
_Static_assert((int)TLS_EOF == SL_NET_TLS_EOF && (int)TLS_CUT_SHORT == SL_NET_TLS_CUT_SHORT && (int)TLS_FAILED == SL_NET_TLS_FAILED, "net's TLS answers are tls_client.h's");

static int session_handshake(void *session, char *why, size_t room) { return (int)tls_handshake(session, why, room); }

static int session_read(void *session, char *into, size_t room, size_t *got, char *why, size_t why_room) {
    bool empty;
    return (int)tls_read(session, into, room, got, &empty, why, why_room);
}

static int session_write(void *session, const char *from, size_t len, char *why, size_t room) { return (int)tls_write(session, from, len, why, room); }

static void session_finish(void *session) { tls_finish(session); }

static void session_close(void *session) { tls_close(session); }

static const SlNetTlsOps OPS = {trust_ready, session_open, session_handshake, session_read, session_write, session_finish, session_close};

static void tls_can_be_used(void) { sl_net_tls_ops = &OPS; }

/* `startTls` asks for its trust set's number first, so whoever reads the table has been here, or had a connection from someone who has. */
int64_t sl_net_tls_config(const SlString *ca_file) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, tls_can_be_used);
    return tls_trust_config(ca_file->bytes, (size_t)ca_file->len);
}
