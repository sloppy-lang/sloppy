/*
 * kTLS, for the socket BIO in http_tls.c: the kernel encrypts what's written to a socket, once OpenSSL has handed it the keys for sending. Then what's written
 * is plain bytes, and a file can go from the page cache to a TLS connection with sendfile, as it does to a plain one. Only sending is handed over: what comes in
 * is still read and decrypted by OpenSSL.
 *
 * OpenSSL asks a BIO to take the keys, and to send a record of its own with its type, such as an alert or a session ticket, through BIO_ctrl codes its bio.h
 * only names in a comment. A BIO that doesn't answer them keeps OpenSSL encrypting, as before. Its socket BIO, which does, would write without MSG_NOSIGNAL and
 * around the simulated sockets of a `sim test`, so this one answers them itself.
 *
 * OpenSSL 3.6 also offers the keys for what comes in, and when that's refused it loses what it had read ahead, such as a request that came with a key update.
 * So it's only ever asked to offer the keys for sending: see http_tls.c. A client is never asked, as it would take the keys for what comes in first.
 *
 * It needs Linux's `tls` module. A program without CAP_NET_ADMIN can't load it, and then the first setsockopt fails and OpenSSL carries on encrypting. There's
 * none on macOS, in a `sim test`, or with an OpenSSL built without it.
 */
#ifndef SLOPPY_KTLS_H
#define SLOPPY_KTLS_H

#include <stdbool.h>

/* The codes below are OpenSSL 3's, and only 3.2 on is answered, when built and when run: 3.2 moved what hands over the keys into its record layer, and this is
 * known to work with 3.5 and 3.6. Ubuntu 24.04's 3.0.13 never got as far as the kernel's tls layer with it, as the Nightly's tests/sendfile showed, so 3.0 and
 * 3.1 encrypt for themselves, as they did, without being offered anything they'd only be refused. */
#if defined(__linux__) && !defined(SL_SIM) && !defined(OPENSSL_NO_KTLS) && defined(SSL_OP_ENABLE_KTLS) && defined(__has_include) && OPENSSL_VERSION_MAJOR == 3 && \
    OPENSSL_VERSION_MINOR >= 2
#if __has_include(<linux/tls.h>)
#define SL_KTLS 1
#endif
#endif

typedef struct KtlsSend {
    bool on; /* the kernel has the keys, and encrypts what's written */
    bool broken; /* it had keys, and couldn't take new ones, so what OpenSSL wrote now would be encrypted twice: nothing more is sent */
    bool typed; /* the next write is a record of OpenSSL's own, of type `type`, and not application data */
    unsigned char type;
} KtlsSend;

#ifdef SL_KTLS
#include <errno.h>
#include <fcntl.h>
#include <linux/tls.h>
#include <stdatomic.h>
#include <string.h>
#include <unistd.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sys/socket.h>

#ifndef SOL_TLS
#define SOL_TLS 282
#endif
#ifndef TCP_ULP
#define TCP_ULP 31
#endif
/* OpenSSL's codes, as its bio.h has them in a comment: take these keys for sending (`number` 1) or receiving (0); send the next write as a record of this
 * type; and send what follows as application data again. They're 72, 74 and 75 in the bio.h of 3.0, 3.5 and 3.6, which keeps those numbers out of use for
 * anything else. The keys come as OpenSSL's ktls.h has them on Linux: Linux's own description, at the start, and then a length this doesn't use. Seen
 * working with 3.5.9, in a VM with the module loaded, and asked for by 3.6.4. A release that changed the codes would send ones this doesn't answer, and then
 * OpenSSL encrypts, as without the module. */
#define KTLS_TAKE_KEYS 72
#define KTLS_SET_TYPE 74
#define KTLS_CLEAR_TYPE 75

/*
 * Whether the kernel can take new keys for sending, as a TLS 1.3 key update needs, which Linux 6.14 added along with a TlsTxRekeyOk line in its tls_stat. A kernel
 * that holds the keys and can't take new ones would have to end the connection at a key update, which is valid TLS, so such a kernel isn't offered them at all.
 * The file is there once the `tls` module is loaded. Until then, or without /proc, the answer is no, and it's looked for again at the next connection; once it's
 * there, the answer is kept for the whole process.
 */
static _Atomic int ktls_rekeys = -1; /* -1 not known yet, 0 no, 1 yes */

static bool ktls_kernel_rekeys(void) {
    const int known = atomic_load_explicit(&ktls_rekeys, memory_order_relaxed);
    if (known >= 0) return known;
    if (OPENSSL_version_major() != 3 || OPENSSL_version_minor() < 2) { /* a library older than the headers, or of another major version, as above */
        atomic_store_explicit(&ktls_rekeys, 0, memory_order_relaxed);
        return false;
    }
    const int fd = open("/proc/net/tls_stat", O_RDONLY | O_CLOEXEC);
    if (fd < 0) return false;
    char text[4096];
    size_t len = 0;
    ssize_t got;
    while (len < sizeof text - 1 && (got = read(fd, text + len, sizeof text - 1 - len)) > 0) len += (size_t)got;
    close(fd);
    text[len] = 0;
    const bool rekeys = strstr(text, "TlsTxRekeyOk") != NULL;
    atomic_store_explicit(&ktls_rekeys, rekeys, memory_order_relaxed);
    return rekeys;
}

/* How long Linux's description of the keys is, from the cipher it starts with. 0 for one it isn't known to take. */
static socklen_t ktls_keys_len(const struct tls_crypto_info *keys) {
    switch (keys->cipher_type) {
    case TLS_CIPHER_AES_GCM_128: return sizeof(struct tls12_crypto_info_aes_gcm_128);
    case TLS_CIPHER_AES_GCM_256: return sizeof(struct tls12_crypto_info_aes_gcm_256);
#ifdef TLS_CIPHER_AES_CCM_128
    case TLS_CIPHER_AES_CCM_128: return sizeof(struct tls12_crypto_info_aes_ccm_128);
#endif
#ifdef TLS_CIPHER_CHACHA20_POLY1305
    case TLS_CIPHER_CHACHA20_POLY1305: return sizeof(struct tls12_crypto_info_chacha20_poly1305);
#endif
    default: return 0;
    }
}

/* What OpenSSL hands over, its ktls_crypto_info_t on Linux, as its include/internal/ktls.h has it: Linux's description of the keys, in a union of those for each
 * cipher, then their length. Built against other headers, the length would be somewhere else, wouldn't match, and the keys would be refused. */
typedef struct KtlsOffered {
    union {
        struct tls_crypto_info info;
        struct tls12_crypto_info_aes_gcm_128 gcm128;
        struct tls12_crypto_info_aes_gcm_256 gcm256;
#ifdef TLS_CIPHER_AES_CCM_128
        struct tls12_crypto_info_aes_ccm_128 ccm128;
#endif
#ifdef TLS_CIPHER_CHACHA20_POLY1305
        struct tls12_crypto_info_chacha20_poly1305 chacha20poly1305;
#endif
    } keys;
    size_t len;
} KtlsOffered;
#endif

/* What a BIO's ctrl answers for OpenSSL's kTLS codes, with `*mine` set, or `*mine` false for any other code, which is the BIO's own. */
static long ktls_control(KtlsSend *k, int fd, int command, long number, void *pointer, bool *mine) {
#ifndef SL_KTLS
    (void)k, (void)fd, (void)number, (void)pointer;
#endif
    *mine = true;
    switch (command) {
#ifdef SL_KTLS
    case BIO_CTRL_GET_KTLS_SEND: return k->on;
    case BIO_CTRL_GET_KTLS_RECV: return 0;
    case KTLS_TAKE_KEYS: {
        if (number != 1) return 0; /* what comes in stays OpenSSL's to decrypt */
        /* Only what can only be TLS 1.3 keys, as Linux describes them, for a cipher it takes, with the length that cipher's have, which is all a server is
         * meant to be offered: anything else is refused. */
        const KtlsOffered *offered = pointer;
        const struct tls_crypto_info *keys = offered ? &offered->keys.info : NULL;
        socklen_t len = keys && keys->version == TLS_1_3_VERSION ? ktls_keys_len(keys) : 0;
        if (len > 0 && len != offered->len) len = 0;
        /* The `tls` layer goes on the socket once. Without the module, that's ENOENT, and nothing has changed. */
        const bool took = len > 0 && (k->on || setsockopt(fd, SOL_TCP, TCP_ULP, "tls", sizeof "tls") == 0 || errno == EEXIST) && setsockopt(fd, SOL_TLS, TLS_TX, keys, len) == 0;
        if (k->on && !took) k->broken = true;
        if (took) k->on = true;
        return took;
    }
    case KTLS_SET_TYPE:
        k->typed = k->on;
        k->type = (unsigned char)number;
        return 0;
    case KTLS_CLEAR_TYPE:
        k->typed = false;
        return 0;
#endif
    default: *mine = false; return 0;
    }
}

/* What a BIO writes, as `send` does. Once the kernel has the keys, a record of OpenSSL's own goes with its type, which the kernel gives the record it makes of
 * it, and nothing goes once the kernel couldn't take new keys. */
static ssize_t ktls_write(KtlsSend *k, int fd, const char *from, size_t len) {
#ifdef SL_KTLS
    if (k->broken) {
        errno = EPIPE;
        return -1;
    }
    if (!k->typed) return sl_io_write(fd, from, len);
    union {
        struct cmsghdr head;
        char room[CMSG_SPACE(1)];
    } control;
    struct iovec iov = {(void *)from, len};
    struct msghdr message = {.msg_iov = &iov, .msg_iovlen = 1, .msg_control = control.room, .msg_controllen = sizeof control.room};
    struct cmsghdr *type = CMSG_FIRSTHDR(&message);
    type->cmsg_level = SOL_TLS;
    type->cmsg_type = TLS_SET_RECORD_TYPE;
    type->cmsg_len = CMSG_LEN(1);
    *CMSG_DATA(type) = k->type;
    message.msg_controllen = type->cmsg_len;
    const ssize_t sent = sl_io_sendmsg(fd, &message);
    if (sent == (ssize_t)len) k->typed = false; /* and what's left of one that went in part goes as the same type */
    return sent;
#else
    (void)k;
    return sl_io_write(fd, from, len);
#endif
}

#endif
