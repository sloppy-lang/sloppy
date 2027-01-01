/*
 * TLS for `import std/fetch`, on OpenSSL. Only a program that reaches `fetch.systemCerts` or `fetch.caFile` builds this and links libssl. The OpenSSL work is
 * tls_client.h's, with the loading of what to trust, which `net` shares, and this is what's fetch's own: HTTP/2 by ALPN, and the table fetch.c calls through.
 *
 * Nothing here parks except waiting for certificates to load. Each call says what it's waiting for, and fetch.c does the waiting, on the scheduler.
 */
#include "tls_client.h"

#include "fetch.h"

#include <pthread.h>

/* What's offered, each with its length in front, most preferred first. HTTP/2 is only offered for a connection that can be shared. */
static const unsigned char PROTOCOLS[] = "\x08http/1.1";
static const unsigned char PROTOCOLS_H2[] = "\x02h2\x08http/1.1";

static bool trust_ready(int64_t config, uint64_t deadline, char *why, size_t room, SlFdWait *waited) {
    return tls_trust_ready(config, "fetch.caFile", deadline, why, room, waited);
}

static void *session_open(int64_t config, int fd, const char *host, bool host_is_ip, bool offer_h2, char *why, size_t room) {
    const unsigned char *protocols = offer_h2 ? PROTOCOLS_H2 : PROTOCOLS;
    const size_t length = offer_h2 ? sizeof PROTOCOLS_H2 - 1 : sizeof PROTOCOLS - 1;
    return tls_session_open(tls_trusts[config - 1].context, fd, host, host_is_ip, protocols, length, why, room);
}

static bool session_spoke_h2(void *session) {
    TlsSession *s = session;
    const unsigned char *chosen = NULL;
    unsigned int len = 0;
    SSL_get0_alpn_selected(s->ssl, &chosen, &len);
    return len == 2 && memcmp(chosen, "h2", 2) == 0;
}

/* tls_client.h's answers are fetch's, in the same order. */
_Static_assert((int)TLS_DONE == (int)FETCH_TLS_DONE && (int)TLS_CUT_SHORT == (int)FETCH_TLS_CUT_SHORT && (int)TLS_FAILED == (int)FETCH_TLS_FAILED, "fetch's TLS answers are tls_client.h's");
_Static_assert((int)TLS_IDLE_QUIET == (int)FETCH_IDLE_QUIET && (int)TLS_IDLE_CLOSED == (int)FETCH_IDLE_CLOSED, "fetch's idle answers are tls_client.h's");

static FetchTlsIo session_handshake(void *session, char *why, size_t room) { return (FetchTlsIo)tls_handshake(session, why, room); }

static FetchTlsIo session_read(void *session, char *into, size_t room, size_t *got, bool *empty, char *why, size_t why_room) {
    return (FetchTlsIo)tls_read(session, into, room, got, empty, why, why_room);
}

static FetchTlsIo session_write(void *session, const char *from, size_t len, char *why, size_t room) { return (FetchTlsIo)tls_write(session, from, len, why, room); }

static FetchTlsIdle session_idle(void *session) { return (FetchTlsIdle)tls_idle(session); }

static void session_finish(void *session) { tls_finish(session); }

static void session_close(void *session) { tls_close(session); }

static const FetchTlsOps OPS = {trust_ready, session_open, session_spoke_h2, session_handshake, session_read, session_write, session_idle, session_finish, session_close};

static void tls_can_be_used(void) { sl_fetch_tls_ops = &OPS; }

/* Each request asks for its trust set's number, so whoever reads the tables has been here, or had a connection from someone who has. */
int64_t sl_fetch_tls_config(SlString *ca_file) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, tls_can_be_used);
    sl_fetch_h2_use();
    return tls_trust_config(ca_file->bytes, (size_t)ca_file->len);
}
