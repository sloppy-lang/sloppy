/*
 * TLS for `import std/http`, on OpenSSL. This is the only file that knows about it, and only a program that reaches `http.tlsFiles` builds this and links libssl.
 *
 * Nothing here parks but `finish_sent`. OpenSSL talks to the socket through the small BIO below, which never blocks, so each call runs to the end on a task's
 * stack, and says what it's waiting for. http.c does the waiting, on the scheduler, and calls again.
 */
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/types.h>
#include <unistd.h>

#include <openssl/bio.h>
#include <openssl/err.h>
#include <openssl/ssl.h>

#include "http.h"
#include "tasks.h"

#ifndef MSG_NOSIGNAL
#define MSG_NOSIGNAL 0 /* macOS doesn't have it. SIGPIPE is ignored from the moment a program listens */
#endif

#include "ktls.h"

/* What a client can ask to speak, most preferred first, each with its length in front. A server that speaks HTTP/2 offers the second. */
static const unsigned char PROTOCOLS[] = "\x08http/1.1";
static const unsigned char PROTOCOLS_H2[] = "\x02h2\x08http/1.1";

typedef struct Session {
    SSL *ssl;
    int fd;
    bool empty; /* the last read off the socket found it had no more */
    bool saw_eof; /* OpenSSL isn't told, which would count as an error, and an error rules out saying goodbye */
    bool broken; /* OpenSSL says not to say goodbye after a failure */
    KtlsSend ktls;
} Session;

static int socket_read(BIO *bio, char *into, int want) {
    Session *s = BIO_get_data(bio);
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
        }
        return -1;
    }
}

static int socket_write(BIO *bio, const char *from, int want) {
    Session *s = BIO_get_data(bio);
    BIO_clear_retry_flags(bio);
    for (;;) {
        const ssize_t sent = ktls_write(&s->ktls, s->fd, from, (size_t)want);
        if (sent >= 0) return (int)sent;
        if (errno == EINTR) continue;
        if (errno == EAGAIN) BIO_set_retry_write(bio);
        return -1;
    }
}

static long socket_control(BIO *bio, int command, long number, void *pointer) {
    Session *s = BIO_get_data(bio);
    bool mine = false;
    const long answer = s ? ktls_control(&s->ktls, s->fd, command, number, pointer, &mine) : 0;
#ifdef SL_KTLS
    /* Offered any keys, which in TLS 1.3 a server is first for sending, it isn't to offer any more: see ktls.h. A key update for sending still goes to the
     * kernel if it has the keys, as OpenSSL keeps the way it sends. */
    if (s && command == KTLS_TAKE_KEYS) SSL_clear_options(s->ssl, SSL_OP_ENABLE_KTLS);
#endif
    if (mine) return answer;
    return command == BIO_CTRL_FLUSH || command == BIO_CTRL_DUP ? 1 : 0; /* every write has already reached the socket */
}

#ifdef SL_KTLS
/* Whether the client offers TLS 1.3, which this server then speaks, as it prefers it, and the kernel can take new keys for a key update. Only then is OpenSSL to
 * offer the kernel the keys: in TLS 1.2 a server takes the keys for what comes in first. Not for a client that asks for smaller records, which OpenSSL won't
 * hand the kernel. */
static int offer_keys_for_tls13(SSL *ssl, int *alert, void *unused) {
    (void)alert, (void)unused;
    const unsigned char *versions, *small;
    size_t len, small_len;
    if (SSL_client_hello_get0_ext(ssl, TLSEXT_TYPE_max_fragment_length, &small, &small_len) == 1) return SSL_CLIENT_HELLO_SUCCESS;
    if (ktls_kernel_rekeys() && SSL_client_hello_get0_ext(ssl, TLSEXT_TYPE_supported_versions, &versions, &len) == 1) {
        for (size_t at = 1; at + 1 < len && at + 1 <= versions[0]; at += 2) {
            if (versions[at] == 3 && versions[at + 1] == 4) SSL_set_options(ssl, SSL_OP_ENABLE_KTLS);
        }
    }
    return SSL_CLIENT_HELLO_SUCCESS;
}

/* After each step of the handshake. Once the server's Finished has gone, OpenSSL has settled how it sends, through the kernel or not, and it may have given up
 * on the kernel without asking the BIO, as for a cipher or a record size its kTLS doesn't do. Either way it isn't to offer any keys after that: the next are
 * those for what comes in, and OpenSSL 3.6 drops what it had read ahead when they're refused, as ktls.h says. OpenSSL calls this as it moves on from a step, so
 * the step it names is done. */
static void handshake_step(const SSL *ssl, int where, int ret) {
    (void)ret;
    if ((where & SSL_CB_LOOP) && SSL_get_state(ssl) == TLS_ST_SW_FINISHED) SSL_clear_options((SSL *)ssl, SSL_OP_ENABLE_KTLS);
}
#endif

static BIO_METHOD *socket_method(void) {
    static _Thread_local BIO_METHOD *method;
    if (!method) {
        method = BIO_meth_new(BIO_get_new_index() | BIO_TYPE_SOURCE_SINK, "sloppy socket");
        if (!method) return NULL;
        BIO_meth_set_read(method, socket_read);
        BIO_meth_set_write(method, socket_write);
        BIO_meth_set_ctrl(method, socket_control);
    }
    return method;
}

static void *session_open(int64_t config, int fd) {
    Session *s = calloc(1, sizeof *s);
    SSL *ssl = s ? SSL_new((SSL_CTX *)config) : NULL;
    BIO_METHOD *method = ssl ? socket_method() : NULL;
    BIO *bio = method ? BIO_new(method) : NULL;
    if (!bio) {
        ERR_clear_error();
        SSL_free(ssl);
        free(s);
        return NULL;
    }
    s->ssl = ssl;
    s->fd = fd;
    BIO_set_data(bio, s);
    BIO_set_init(bio, 1);
    SSL_set_bio(ssl, bio, bio);
    SSL_set_accept_state(ssl);
    return s;
}

static HttpTlsIo result_of(Session *s, int returned) {
    switch (SSL_get_error(s->ssl, returned)) {
    case SSL_ERROR_WANT_READ: return s->saw_eof ? HTTP_TLS_EOF : HTTP_TLS_WANT_READ;
    case SSL_ERROR_WANT_WRITE: return HTTP_TLS_WANT_WRITE;
    case SSL_ERROR_ZERO_RETURN: return HTTP_TLS_EOF;
    default:
        s->broken = true;
        return HTTP_TLS_FAILED;
    }
}

static HttpTlsIo session_handshake(void *session) {
    Session *s = session;
    ERR_clear_error();
    const int returned = SSL_do_handshake(s->ssl);
    return returned == 1 ? HTTP_TLS_OK : result_of(s, returned);
}

static HttpTlsIo session_read(void *session, char *into, size_t room, size_t *got, bool *empty) {
    Session *s = session;
    ERR_clear_error();
    const int returned = SSL_read_ex(s->ssl, into, room, got);
    if (returned != 1) return result_of(s, returned);
    /* Reading stops at the end of a record, which may leave more in OpenSSL's buffer. */
    *empty = s->empty && !SSL_has_pending(s->ssl);
    return HTTP_TLS_OK;
}

static HttpTlsIo session_write(void *session, const char *from, size_t len) {
    Session *s = session;
    ERR_clear_error();
    size_t wrote;
    const int returned = SSL_write_ex(s->ssl, from, len, &wrote);
    return returned == 1 ? HTTP_TLS_OK : result_of(s, returned);
}

/* One try, since this can run while a task is being cancelled, and a client that isn't reading doesn't get to hold up the end of the connection. */
static void session_finish(void *session) {
    Session *s = session;
    if (s->broken) return;
    ERR_clear_error();
    (void)SSL_shutdown(s->ssl);
    ERR_clear_error();
}

static void session_close(void *session) {
    Session *s = session;
    SSL_free(s->ssl); /* and the BIO with it */
    free(s);
}

/* Whether the kernel encrypts what's written, so a file's bytes can go to the socket with sendfile, as SSL_sendfile would send them. Every write before has gone
 * whole, so OpenSSL has nothing of its own waiting to go ahead of them. */
static bool session_kernel_sends(void *session) { return ((Session *)session)->ktls.on; }

typedef struct Finishing {
    Session *s;
    int64_t wait_ms;
    _Atomic bool done;
} Finishing;

/* On the pool: the close_notify from a socket that waits for room. The kernel's tls layer sends what it still holds ahead of a record OpenSSL gives it, waiting
 * for room for each as a blocking socket does, so once this is back all of it has reached the socket, or the client stopped taking it, or the task cut it off. */
static void finish_blocking(void *arg) {
    Finishing *f = arg;
    const int flags = fcntl(f->s->fd, F_GETFL);
    if (flags < 0 || fcntl(f->s->fd, F_SETFL, flags & ~O_NONBLOCK) != 0) {
        session_finish(f->s);
    } else {
        const struct timeval wait = {f->wait_ms / 1000, (f->wait_ms % 1000) * 1000}, none = {0, 0};
        setsockopt(f->s->fd, SOL_SOCKET, SO_SNDTIMEO, &wait, sizeof wait);
        session_finish(f->s);
        setsockopt(f->s->fd, SOL_SOCKET, SO_SNDTIMEO, &none, sizeof none);
        fcntl(f->s->fd, F_SETFL, flags);
    }
    atomic_store(&f->done, true);
}

/* The most a connection's end waits for what's left of it to go: a client taking a little before each SO_SNDTIMEO would otherwise hold it as long as it liked. */
#define FINISHING_MS 5000

/* How many of those can be on the blocking pool at once. It has four threads or more, for everything that waits on the system, as reading a file does, so
 * it always has two for everything else. The rest wait here for a place, for as long as they'd wait once they had one. */
#define FINISHING_AT_ONCE 2
static _Atomic int finishing;

/* Only for a connection whose session nothing else uses meanwhile, since the pool's thread uses it while the task waits. A close waits `limit` at most for a
 * place and `limit` at most once it has one, so about twice that in all, however many others are waiting. One that gets no place by then says it's done without
 * waiting, as without kTLS, and under many slow clients at once that can lose the end of a big answer. A connection cut at its deadline may be reset rather than
 * closed, if the client had sent something that wasn't read. */
static void session_finish_sent(void *session, int64_t wait_ms) {
    Session *s = session;
    if (!s->ktls.on || s->broken || wait_ms <= 0) { /* no readTimeout is no time to wait */
        session_finish(s);
        return;
    }
    const int64_t limit = wait_ms < FINISHING_MS ? wait_ms : FINISHING_MS;
    const uint64_t place_by = sl_now_ns() + (uint64_t)limit * 1000000ull;
    for (int64_t ms = 1;; ms = ms < 64 ? ms * 2 : 64) {
        int now = atomic_load(&finishing);
        if (now < FINISHING_AT_ONCE && atomic_compare_exchange_weak(&finishing, &now, now + 1)) break;
        sl_sleep_ms(ms);
        if (sl_unwinding || sl_now_ns() >= place_by) {
            session_finish(s);
            return;
        }
    }
    Finishing f = {s, limit, false};
    sl_blocking_detached(finish_blocking, &f);
    /* The pool's thread has the session until it's done, so this waits for that even if the task is being cancelled, as a `defer` does. At the deadline the
     * socket is shut both ways, which ends a send waiting for room at once. */
    const SlDefer shielded = sl_defer_begin();
    const uint64_t deadline = sl_now_ns() + (uint64_t)limit * 1000000ull;
    bool cut = false;
    for (int64_t ms = 1; !atomic_load(&f.done); ms = ms < 16 ? ms * 2 : 16) {
        if (!cut && sl_now_ns() >= deadline) {
            sl_io_shutdown(s->fd, SHUT_RDWR);
            cut = true;
        }
        sl_sleep_ms(ms);
    }
    sl_defer_end(shielded);
    atomic_fetch_sub(&finishing, 1);
}

static void offer_h2(int64_t config);
static const HttpTlsOps OPS = {session_open, session_handshake, session_read, session_write, session_finish, session_close, session_kernel_sends, session_finish_sent, offer_h2};

static _Thread_local char why[512];

static void say_why(const char *what, const SlString *path) {
    const unsigned long code = ERR_peek_error();
    /* A file that can't be opened is the system's error, which OpenSSL has no words for. */
    const char *reason = !code ? NULL : ERR_GET_LIB(code) == ERR_LIB_SYS ? strerror(ERR_GET_REASON(code)) : ERR_reason_error_string(code);
    snprintf(why, sizeof why, "%s %.256s: %s", what, path->bytes, reason ? reason : "OpenSSL didn't say why");
    ERR_clear_error();
}

SlString *sl_http_tls_error(void) { return sl_string_copy_valid(why, (int64_t)strlen(why)); } /* `%.256s` can cut a character in the path in two */

/* An encrypted key would otherwise have OpenSSL ask for its password on the terminal. */
static int no_password(char *buffer, int size, int writing, void *unused) {
    (void)buffer, (void)size, (void)writing, (void)unused;
    return -1;
}

static int choose_protocol(SSL *ssl, const unsigned char **chosen, unsigned char *chosen_len, const unsigned char *offered, unsigned int offered_len, void *h2) {
    (void)ssl;
    unsigned char *picked;
    const unsigned char *ours = h2 ? PROTOCOLS_H2 : PROTOCOLS;
    const unsigned int ours_len = h2 ? sizeof PROTOCOLS_H2 - 1 : sizeof PROTOCOLS - 1;
    /* RFC 7301: a client that offers nothing this speaks is told so, rather than left to find out what it's connected to. */
    if (SSL_select_next_proto(&picked, chosen_len, ours, ours_len, offered, offered_len) != OPENSSL_NPN_NEGOTIATED) return SSL_TLSEXT_ERR_ALERT_FATAL;
    *chosen = picked;
    return SSL_TLSEXT_ERR_OK;
}

static void offer_h2(int64_t config) { SSL_CTX_set_alpn_select_cb((SSL_CTX *)config, choose_protocol, (void *)1); }

static void tls_can_be_used(void) { sl_http_tls_ops = &OPS; }

int64_t sl_http_tls_load(SlString *cert, SlString *key) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, tls_can_be_used);
    if (memchr(cert->bytes, 0, (size_t)cert->len) || memchr(key->bytes, 0, (size_t)key->len)) {
        snprintf(why, sizeof why, "a certificate or key's path can't have a NUL in it");
        return 0;
    }
    /* This lives as long as the process, shared by every listener and connection that uses it. Its ticket keys are made here and every worker uses the same ones,
     * so a session started with one worker can be resumed with another. */
    SSL_CTX *config = SSL_CTX_new(TLS_server_method());
    if (!config) {
        snprintf(why, sizeof why, "OpenSSL can't start");
        ERR_clear_error();
        return 0;
    }
    SSL_CTX_set_default_passwd_cb(config, no_password);
    if (SSL_CTX_use_certificate_chain_file(config, cert->bytes) != 1) {
        say_why("can't use the certificate in", cert);
    } else if (SSL_CTX_use_PrivateKey_file(config, key->bytes, SSL_FILETYPE_PEM) != 1) {
        say_why("can't use the private key in", key);
    } else if (SSL_CTX_check_private_key(config) != 1) {
        /* Loading only checks a key against a certificate of its own type. A key of another type gets as far as the first handshake, then fails every one. */
        say_why("the certificate doesn't belong with the private key in", key);
    } else {
        SSL_CTX_set_min_proto_version(config, TLS1_2_VERSION);
        /* A server-side cache would be per worker and grow. Tickets are the client's to hold, and work across workers. */
        SSL_CTX_set_session_cache_mode(config, SSL_SESS_CACHE_OFF);
        SSL_CTX_set_mode(config, SSL_MODE_RELEASE_BUFFERS); /* about 20 KiB less for a connection with nothing to do */
        /* HTTP/2 writes from a buffer that can grow while the socket's full, so by the time a write is tried again it may have moved, with the same bytes in it. */
        SSL_CTX_set_mode(config, SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER);
        SSL_CTX_set_read_ahead(config, 1); /* or every record takes two reads: its header, and then the rest */
        SSL_CTX_set_alpn_select_cb(config, choose_protocol, NULL);
#ifdef SL_KTLS
        SSL_CTX_set_client_hello_cb(config, offer_keys_for_tls13, NULL); /* the kernel encrypts what's sent, where it can: see ktls.h */
        SSL_CTX_set_info_callback(config, handshake_step);
#endif
        return (int64_t)config;
    }
    SSL_CTX_free(config);
    return 0;
}
