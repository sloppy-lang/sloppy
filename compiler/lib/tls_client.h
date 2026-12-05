/*
 * A TLS client on OpenSSL, for the libraries that speak it over a socket of their own: `fetch`, in fetch_tls.c, and `net`, in sl_net_tls.c. It's a header, as
 * websocket.h is, so each is built with its own copy and neither has to link the other. A program links one only if it reaches that library's way of naming
 * what to trust.
 *
 * Nothing here parks but loading the certificates to trust, which both share too. OpenSSL talks to the socket through the small BIO below, which never blocks,
 * so each call runs to the end on a task's stack and says what it's waiting for, and the library that included this does the waiting, on the scheduler. It's
 * http_tls.c's BIO, copied so a server needn't link a client.
 */
#ifndef TLS_CLIENT_H
#define TLS_CLIENT_H

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

#include <openssl/bio.h>
#include <openssl/err.h>
#include <openssl/ssl.h>
#include <openssl/x509.h>
#include <openssl/x509v3.h>

#include "tasks.h"

#ifndef MSG_NOSIGNAL
#define MSG_NOSIGNAL 0 /* macOS doesn't have it, and each library sets SO_NOSIGPIPE on its sockets */
#endif

typedef enum TlsIo { TLS_DONE, TLS_WANT_READ, TLS_WANT_WRITE, TLS_EOF, TLS_CUT_SHORT, TLS_FAILED } TlsIo;
typedef enum TlsIdle { TLS_IDLE_QUIET, TLS_IDLE_DATA, TLS_IDLE_CLOSED } TlsIdle;

typedef struct TlsSession {
    SSL *ssl;
    int fd;
    bool empty; /* the last read off the socket found it had no more */
    bool saw_eof; /* OpenSSL isn't told, which would count as an error, and it's for the caller to say what that means */
    bool gone; /* the socket itself failed, which isn't anything TLS has an opinion on */
    bool broken; /* OpenSSL says not to say goodbye after a failure */
} TlsSession;

static int tls_socket_read(BIO *bio, char *into, int want) {
    TlsSession *s = BIO_get_data(bio);
    BIO_clear_retry_flags(bio);
    for (;;) {
        const ssize_t got = sl_io_read(s->fd, into, (size_t)want);
        if (got > 0) {
            s->empty = got < want;
            return (int)got;
        }
        if (got == 0) {
            s->saw_eof = true;
            s->empty = true;
            BIO_set_retry_read(bio);
            return -1;
        }
        if (errno == EINTR) continue;
        if (errno == EAGAIN) {
            s->empty = true;
            BIO_set_retry_read(bio);
        } else {
            s->gone = true;
        }
        return -1;
    }
}

static int tls_socket_write(BIO *bio, const char *from, int want) {
    TlsSession *s = BIO_get_data(bio);
    BIO_clear_retry_flags(bio);
    for (;;) {
        const ssize_t sent = sl_io_write(s->fd, from, (size_t)want);
        if (sent >= 0) return (int)sent;
        if (errno == EINTR) continue;
        if (errno == EAGAIN) {
            BIO_set_retry_write(bio);
        } else {
            s->gone = true;
        }
        return -1;
    }
}

static long tls_socket_control(BIO *bio, int command, long number, void *pointer) {
    (void)bio, (void)number, (void)pointer;
    return command == BIO_CTRL_FLUSH || command == BIO_CTRL_DUP ? 1 : 0; /* every write has already reached the socket */
}

static BIO_METHOD *tls_socket_method(void) {
    static _Thread_local BIO_METHOD *method;
    if (!method) {
        method = BIO_meth_new(BIO_get_new_index() | BIO_TYPE_SOURCE_SINK, "sloppy socket");
        if (!method) return NULL;
        BIO_meth_set_read(method, tls_socket_read);
        BIO_meth_set_write(method, tls_socket_write);
        BIO_meth_set_ctrl(method, tls_socket_control);
    }
    return method;
}

static void tls_openssl_reason(char *why, size_t room, const char *what) {
    const char *reason = ERR_reason_error_string(ERR_peek_last_error());
    snprintf(why, room, "%s: %s", what, reason ? reason : "OpenSSL didn't say why");
    ERR_clear_error();
}

/* OpenSSL's default places for those, which SSL_CERT_FILE and SSL_CERT_DIR can change. An empty image has none of them, and verifying against nothing only says the issuer
 * is unknown, which hides what's actually wrong. */
static bool tls_system_has_certificates(void) {
    const char *file = getenv(X509_get_default_cert_file_env());
    const char *dir = getenv(X509_get_default_cert_dir_env());
    return access(file ? file : X509_get_default_cert_file(), R_OK) == 0 || access(dir ? dir : X509_get_default_cert_dir(), R_OK) == 0;
}

/* Certificates to trust, loaded into a context for new sessions. */
typedef struct TlsLoad {
    char *file; /* empty for the system's */
    const char *instead; /* what a program writes to name a file of its own, for when the system has none */
    SSL_CTX *context; /* NULL, with `why`, if it couldn't */
    char why[256];
} TlsLoad;

/* On the pool, so it can't touch anything of Sloppy's. */
static void tls_load_run(void *arg) {
    TlsLoad *l = arg;
    SSL_CTX *context = SSL_CTX_new(TLS_client_method());
    if (!context) {
        tls_openssl_reason(l->why, sizeof l->why, "OpenSSL can't start");
        return;
    }
    bool loaded;
    if (*l->file) {
        /* Opening a FIFO would wait forever, holding one of the pool's threads all that time. */
        struct stat seen;
        if (stat(l->file, &seen) != 0) {
            snprintf(l->why, sizeof l->why, "can't use the certificates in %.128s: %s", l->file, strerror(errno));
            loaded = false;
        } else if (!S_ISREG(seen.st_mode)) {
            snprintf(l->why, sizeof l->why, "can't use the certificates in %.128s: it isn't a file", l->file);
            loaded = false;
        } else {
            loaded = SSL_CTX_load_verify_locations(context, l->file, NULL) == 1;
            if (!loaded) {
                char what[160];
                snprintf(what, sizeof what, "can't use the certificates in %.128s", l->file);
                tls_openssl_reason(l->why, sizeof l->why, what);
            }
        }
    } else if (!tls_system_has_certificates()) {
        snprintf(l->why, sizeof l->why, "this system has no certificates to check a server's against, which an empty image doesn't: copy %.100s in, or use `%s`", X509_get_default_cert_file(), l->instead);
        loaded = false;
    } else {
        loaded = SSL_CTX_set_default_verify_paths(context) == 1;
        if (!loaded) tls_openssl_reason(l->why, sizeof l->why, "can't use the system's certificates");
    }
    if (!loaded) {
        SSL_CTX_free(context);
        return;
    }
    SSL_CTX_set_verify(context, SSL_VERIFY_PEER, NULL);
    SSL_CTX_set_min_proto_version(context, TLS1_2_VERSION);
    SSL_CTX_set_session_cache_mode(context, SSL_SESS_CACHE_OFF);
    SSL_CTX_set_mode(context, SSL_MODE_RELEASE_BUFFERS); /* about 20 KiB less for a connection with nothing to do */
    /* HTTP/2 writes from a buffer that grows while the socket's full, so by the time a write is tried again it may have moved, with the same bytes in it. */
    SSL_CTX_set_mode(context, SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER);
    SSL_CTX_set_read_ahead(context, 1); /* or every record takes two reads: its header, and then the rest */
    l->context = context;
}

static void tls_load_drop(void *arg) {
    TlsLoad *l = arg;
    if (l->context) SSL_CTX_free(l->context);
    free(l->file);
    free(l);
}

/*
 * Sets of certificates to trust, by number. `tls_trust_config` only writes one down, as it can be called for each connection and reading a large bundle takes
 * noticeable time. The first connection that needs one loads it on the pool, under its deadline, and anyone who needs it meanwhile waits for that. It's kept
 * from then on. A failed load is tried again by the next, as what's wrong with a file can be put right. Each thread has its own, as a context is used by the
 * thread that made it.
 */
typedef struct TlsTrust {
    char *file; /* empty for the system's */
    size_t file_len;
    SSL_CTX *context;
    bool loading;
} TlsTrust;
static _Thread_local TlsTrust *tls_trusts;
static _Thread_local int64_t tls_trust_count;

/* Each `tls_trust_ready` that isn't first waits on the one that is, in small steps, since this is about as rare as a thing here can be. */
#define TLS_OTHERS_LOOK_MS 2

/* Whether set `config` is loaded, loading it if it isn't, by `deadline`. False with `*waited` SL_FD_TIMEOUT or SL_FD_CANCELLED if it ran out of time or was
 * cancelled first, and otherwise with `why`. `instead` is what a program writes to name a file of its own. */
static bool tls_trust_ready(int64_t config, const char *instead, uint64_t deadline, char *why, size_t room, SlFdWait *waited) {
    *waited = SL_FD_READY;
    if (config < 1 || config > tls_trust_count) {
        snprintf(why, room, "there's no such set of certificates");
        return false;
    }
    const int64_t id = config - 1;
    while (tls_trusts[id].loading) {
        if (deadline && sl_now_ns() >= deadline) {
            *waited = SL_FD_TIMEOUT;
            return false;
        }
        sl_sleep_ms(TLS_OTHERS_LOOK_MS);
        if (sl_unwinding) {
            *waited = SL_FD_CANCELLED;
            return false;
        }
    }
    if (tls_trusts[id].context) return true;
    /* C would only see the part before it, which may be a file too. */
    if (strlen(tls_trusts[id].file) != tls_trusts[id].file_len) {
        snprintf(why, room, "a path to certificates can't have a NUL in it");
        return false;
    }
    TlsLoad *l = calloc(1, sizeof *l);
    char *file = l ? strdup(tls_trusts[id].file) : NULL;
    if (!file) abort();
    l->file = file;
    l->instead = instead;
    tls_trusts[id].loading = true;
    bool failed = false;
#ifdef SL_SIM
    /* A simulated test can't wait on a pipe, and does the blocking pool's work where it's asked for, with its clock standing still, so this is done here. */
    tls_load_run(l);
#else
    *waited = sl_blocking_until(tls_load_run, tls_load_drop, l, deadline, &failed);
#endif
    tls_trusts[id].loading = false; /* whether or not it was cancelled or ran out of time: the next to come tries again */
    if (failed) {
        snprintf(why, room, "there are no descriptors or memory left to load certificates with");
        tls_load_drop(l);
        return false;
    }
    if (*waited != SL_FD_READY) return false;
    if (!l->context) {
        snprintf(why, room, "%s", l->why);
        tls_load_drop(l);
        return false;
    }
    tls_trusts[id].context = l->context;
    l->context = NULL;
    tls_load_drop(l);
    return true;
}

/* A set's number, which is the same each time for the same file. An empty one is the system's. It reads nothing yet. */
static int64_t tls_trust_config(const char *ca_file, size_t len) {
    for (int64_t i = 0; i < tls_trust_count; i++) {
        if (tls_trusts[i].file_len == len && memcmp(tls_trusts[i].file, ca_file, len) == 0) return i + 1;
    }
    TlsTrust *grown = realloc(tls_trusts, (size_t)(tls_trust_count + 1) * sizeof *tls_trusts);
    char *file = malloc(len + 1);
    if (!grown || !file) abort();
    tls_trusts = grown;
    memcpy(file, ca_file, len);
    file[len] = 0;
    tls_trusts[tls_trust_count] = (TlsTrust){.file = file, .file_len = len};
    return ++tls_trust_count;
}

/* A session on `fd` that checks the server is `host`. `protocols` is what ALPN offers, each with its length in front, or NULL for nothing. */
static TlsSession *tls_session_open(SSL_CTX *context, int fd, const char *host, bool host_is_ip, const unsigned char *protocols, size_t protocols_len, char *why, size_t room) {
    TlsSession *s = calloc(1, sizeof *s);
    SSL *ssl = s ? SSL_new(context) : NULL;
    BIO_METHOD *method = ssl ? tls_socket_method() : NULL;
    BIO *bio = method ? BIO_new(method) : NULL;
    if (!bio) {
        tls_openssl_reason(why, room, "can't start TLS");
        SSL_free(ssl);
        free(s);
        return NULL;
    }
    s->ssl = ssl;
    s->fd = fd;
    BIO_set_data(bio, s);
    BIO_set_init(bio, 1);
    SSL_set_bio(ssl, bio, bio);
    SSL_set_connect_state(ssl);
    if (protocols) SSL_set_alpn_protos(ssl, protocols, (unsigned int)protocols_len);
    /* Only a certificate's alternative names count, as they've had to for browsers for years. */
    SSL_set_hostflags(ssl, X509_CHECK_FLAG_NEVER_CHECK_SUBJECT | X509_CHECK_FLAG_NO_PARTIAL_WILDCARDS);
    const int named = host_is_ip ? X509_VERIFY_PARAM_set1_ip_asc(SSL_get0_param(ssl), host) : SSL_set1_host(ssl, host);
    /* What's offered to name a server is only ever a name: SNI has no way to say an address. */
    const int told = host_is_ip ? 1 : (int)SSL_set_tlsext_host_name(ssl, host);
    if (named != 1 || told != 1) {
        tls_openssl_reason(why, room, "can't check that name");
        SSL_free(ssl);
        free(s);
        return NULL;
    }
    return s;
}

static TlsIo tls_result_of(TlsSession *s, int returned, char *why, size_t room) {
    const int kind = SSL_get_error(s->ssl, returned);
    switch (kind) {
    case SSL_ERROR_WANT_READ: return s->saw_eof ? TLS_CUT_SHORT : TLS_WANT_READ;
    case SSL_ERROR_WANT_WRITE: return TLS_WANT_WRITE;
    case SSL_ERROR_ZERO_RETURN: return TLS_EOF;
    default:
        s->broken = true;
        if (s->gone) return TLS_CUT_SHORT;
        tls_openssl_reason(why, room, "TLS failed");
        return TLS_FAILED;
    }
}

static TlsIo tls_handshake(TlsSession *s, char *why, size_t room) {
    ERR_clear_error();
    const int returned = SSL_do_handshake(s->ssl);
    if (returned == 1) return TLS_DONE;
    const TlsIo io = tls_result_of(s, returned, why, room);
    if (io == TLS_WANT_READ || io == TLS_WANT_WRITE) return io;
    const long verdict = SSL_get_verify_result(s->ssl);
    if (verdict != X509_V_OK) {
        snprintf(why, room, "its certificate won't do: %s", X509_verify_cert_error_string(verdict));
    } else if (io != TLS_FAILED) {
        snprintf(why, room, "the connection closed during the TLS handshake");
    }
    return TLS_FAILED;
}

/* `*empty` is whether the socket has nothing more, so that reading again before it says otherwise would only cost a call. */
static TlsIo tls_read(TlsSession *s, char *into, size_t room, size_t *got, bool *empty, char *why, size_t why_room) {
    ERR_clear_error();
    const int returned = SSL_read_ex(s->ssl, into, room, got);
    if (returned != 1) return tls_result_of(s, returned, why, why_room);
    /* Reading stops at the end of a record, which may leave more in OpenSSL's buffer. */
    *empty = s->empty && !SSL_has_pending(s->ssl);
    return TLS_DONE;
}

/* All of it, or it must be called again with the same bytes. */
static TlsIo tls_write(TlsSession *s, const char *from, size_t len, char *why, size_t room) {
    ERR_clear_error();
    size_t wrote;
    const int returned = SSL_write_ex(s->ssl, from, len, &wrote);
    return returned == 1 ? TLS_DONE : tls_result_of(s, returned, why, room);
}

/* Whether anything has come in since the last answer. */
static TlsIdle tls_idle(TlsSession *s) {
    if (s->saw_eof || s->gone || s->broken) return TLS_IDLE_CLOSED;
    ERR_clear_error();
    char one;
    size_t got;
    /* This takes in whatever's there, so a session ticket or a goodbye counts as what it is, and nothing's lost. */
    if (SSL_peek_ex(s->ssl, &one, 1, &got) == 1) return TLS_IDLE_DATA;
    char why[8];
    const TlsIo io = tls_result_of(s, 0, why, sizeof why);
    ERR_clear_error();
    return io == TLS_WANT_READ || io == TLS_WANT_WRITE ? TLS_IDLE_QUIET : TLS_IDLE_CLOSED;
}

/* One try, since this can run while a task is being cancelled, and a server that isn't reading doesn't get to hold up the end of a connection. */
static void tls_finish(TlsSession *s) {
    if (s->broken || s->gone) return;
    ERR_clear_error();
    (void)SSL_shutdown(s->ssl);
    ERR_clear_error();
}

static void tls_close(TlsSession *s) {
    SSL_free(s->ssl); /* and the BIO with it */
    free(s);
}

#endif
