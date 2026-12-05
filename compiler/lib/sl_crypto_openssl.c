/*
 * The part of `import std/crypto` that's OpenSSL's: public-key signatures, AES-256-GCM and Argon2id. Only a program that reaches one of these functions builds this
 * and links libcrypto; `import std/jwt` checks its signatures here too. A key is held by the program as DER, SPKI for a public one and PKCS#8 for a private one, and is
 * made again for each use, so there's nothing to free or keep in step between threads. "JWT" in compiler/docs/internals.md says what that costs.
 *
 * OpenSSL's error queue is per thread and fetch_tls.c reads it, so whatever fails here clears it before returning.
 */
#include "sl_crypto.h"

#include <openssl/bn.h>
#include <openssl/core_names.h>
#include <openssl/crypto.h>
#include <openssl/ec.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/kdf.h>
#include <openssl/param_build.h>
#include <openssl/pem.h>
#include <openssl/rand.h>
#include <openssl/rsa.h>
#include <openssl/x509.h>
#include <string.h>

enum { KIND_ED25519 = 1, KIND_P256 = 2, KIND_RSA = 3 };
enum { RS256, PS256, ES256, EDDSA };

/* RFC 7518 asks for at least 2048 bits, and a verify gets slower with the size of a key that came from outside. */
enum { RSA_MIN_BITS = 2048, RSA_MAX_BITS = 8192, P256_SIDE = 32, P256_SIGNATURE = 64, ED25519_KEY = 32, ED25519_SIGNATURE = 64 };
enum { GCM_KEY = 32, GCM_NONCE = 12, GCM_TAG = 16 };

/* What kind of key this is, or 0 for one that isn't usable here: another algorithm or curve, an RSA key of the wrong size, or one with an exponent that's even or 1. */
static int kind_of(EVP_PKEY *key) {
    if (!key) return 0;
    if (EVP_PKEY_is_a(key, "ED25519")) return KIND_ED25519;
    if (EVP_PKEY_is_a(key, "EC")) {
        char group[64];
        bool p256 = EVP_PKEY_get_utf8_string_param(key, OSSL_PKEY_PARAM_GROUP_NAME, group, sizeof group, NULL) == 1 && strcmp(group, SN_X9_62_prime256v1) == 0;
        return p256 ? KIND_P256 : 0;
    }
    if (EVP_PKEY_is_a(key, "RSA")) {
        BIGNUM *e = NULL;
        int bits = EVP_PKEY_get_bits(key);
        bool good = bits >= RSA_MIN_BITS && bits <= RSA_MAX_BITS && EVP_PKEY_get_bn_param(key, OSSL_PKEY_PARAM_RSA_E, &e) == 1 && BN_is_odd(e) && !BN_is_one(e);
        BN_free(e);
        return good ? KIND_RSA : 0;
    }
    return 0;
}

/* The kind's byte, then the key's DER: SPKI, or PKCS#8 for a private one. Takes the key, and NULL in gives NULL out. */
static SlString *held(EVP_PKEY *key, bool private) {
    SlString *out = NULL;
    int kind = kind_of(key);
    unsigned char *der = NULL;
    int size = -1;
    if (kind != 0 && private) {
        PKCS8_PRIV_KEY_INFO *info = EVP_PKEY2PKCS8(key);
        if (info) size = i2d_PKCS8_PRIV_KEY_INFO(info, &der);
        PKCS8_PRIV_KEY_INFO_free(info);
    } else if (kind != 0) {
        size = i2d_PUBKEY(key, &der);
    }
    if (size > 0) {
        char *bytes = sl_buf_alloc((size_t)size + 2);
        bytes[0] = (char)kind;
        memcpy(bytes + 1, der, (size_t)size);
        bytes[size + 1] = 0;
        out = sl_string_take(bytes, size + 1);
    }
    if (der) OPENSSL_clear_free(der, size > 0 ? (size_t)size : 0);
    EVP_PKEY_free(key);
    ERR_clear_error();
    return out;
}

static EVP_PKEY *public_key(const SlString *der) {
    const unsigned char *at = (const unsigned char *)der->bytes;
    return d2i_PUBKEY(NULL, &at, (long)der->len);
}

static EVP_PKEY *private_key(const SlString *der) {
    const unsigned char *at = (const unsigned char *)der->bytes;
    return d2i_AutoPrivateKey(NULL, &at, (long)der->len);
}

/* A PEM that asks for a passphrase gets none, so an encrypted one doesn't read. */
static int no_passphrase(char *buf, int size, int writing, void *data) {
    (void)buf, (void)size, (void)writing, (void)data;
    return 0;
}

static BIO *reading(const SlString *text) { return text->len > 0 && text->len < INT32_MAX ? BIO_new_mem_buf(text->bytes, (int)text->len) : NULL; }

SlString *sl_openssl_public_pem(const SlString *pem) {
    BIO *in = reading(pem);
    EVP_PKEY *key = in ? PEM_read_bio_PUBKEY(in, NULL, no_passphrase, NULL) : NULL;
    BIO_free(in);
    return held(key, false);
}

SlString *sl_openssl_private_pem(const SlString *pem) {
    BIO *in = reading(pem);
    EVP_PKEY *key = in ? PEM_read_bio_PrivateKey(in, NULL, no_passphrase, NULL) : NULL;
    BIO_free(in);
    return held(key, true);
}

static EVP_PKEY *from_params(const char *type, OSSL_PARAM_BLD *built) {
    EVP_PKEY *key = NULL;
    OSSL_PARAM *params = OSSL_PARAM_BLD_to_param(built);
    EVP_PKEY_CTX *ctx = EVP_PKEY_CTX_new_from_name(NULL, type, NULL);
    if (params && ctx && EVP_PKEY_fromdata_init(ctx) == 1) EVP_PKEY_fromdata(ctx, &key, EVP_PKEY_PUBLIC_KEY, params);
    EVP_PKEY_CTX_free(ctx);
    OSSL_PARAM_free(params);
    return key;
}

/* `kind_of` checks its size and exponent. */
SlString *sl_openssl_rsa_public(const SlString *modulus, const SlString *exponent) {
    EVP_PKEY *key = NULL;
    BIGNUM *n = BN_bin2bn((const unsigned char *)modulus->bytes, (int)modulus->len, NULL);
    BIGNUM *e = BN_bin2bn((const unsigned char *)exponent->bytes, (int)exponent->len, NULL);
    OSSL_PARAM_BLD *built = OSSL_PARAM_BLD_new();
    if (modulus->len <= RSA_MAX_BITS / 8 + 1 && exponent->len <= 8 && n && e && built && OSSL_PARAM_BLD_push_BN(built, OSSL_PKEY_PARAM_RSA_N, n) && OSSL_PARAM_BLD_push_BN(built, OSSL_PKEY_PARAM_RSA_E, e)) {
        key = from_params("RSA", built);
    }
    OSSL_PARAM_BLD_free(built);
    BN_free(n);
    BN_free(e);
    return held(key, false);
}

/* OpenSSL checks that the point's on the curve as it reads it. */
SlString *sl_openssl_p256_public(const SlString *x, const SlString *y) {
    if (x->len != P256_SIDE || y->len != P256_SIDE) return NULL;
    unsigned char point[1 + 2 * P256_SIDE] = {POINT_CONVERSION_UNCOMPRESSED};
    memcpy(point + 1, x->bytes, P256_SIDE);
    memcpy(point + 1 + P256_SIDE, y->bytes, P256_SIDE);
    EVP_PKEY *key = NULL;
    OSSL_PARAM_BLD *built = OSSL_PARAM_BLD_new();
    if (built && OSSL_PARAM_BLD_push_utf8_string(built, OSSL_PKEY_PARAM_GROUP_NAME, SN_X9_62_prime256v1, 0) && OSSL_PARAM_BLD_push_octet_string(built, OSSL_PKEY_PARAM_PUB_KEY, point, sizeof point)) {
        key = from_params("EC", built);
    }
    OSSL_PARAM_BLD_free(built);
    return held(key, false);
}

SlString *sl_openssl_ed25519_public(const SlString *raw) {
    if (raw->len != ED25519_KEY) return NULL;
    return held(EVP_PKEY_new_raw_public_key(EVP_PKEY_ED25519, NULL, (const unsigned char *)raw->bytes, ED25519_KEY), false);
}

SlString *sl_openssl_ed25519_private(const SlString *seed) {
    if (seed->len != ED25519_KEY) return NULL;
    return held(EVP_PKEY_new_raw_private_key(EVP_PKEY_ED25519, NULL, (const unsigned char *)seed->bytes, ED25519_KEY), true);
}

SlString *sl_openssl_generate(int64_t kind) {
    EVP_PKEY *key = kind == KIND_ED25519 ? EVP_PKEY_Q_keygen(NULL, NULL, "ED25519") : kind == KIND_P256 ? EVP_PKEY_Q_keygen(NULL, NULL, "EC", SN_X9_62_prime256v1) : NULL;
    return held(key, true);
}

SlString *sl_openssl_public_of(const SlString *der) {
    EVP_PKEY *key = private_key(der);
    unsigned char *spki = NULL;
    int size = key ? i2d_PUBKEY(key, &spki) : -1;
    EVP_PKEY_free(key);
    EVP_PKEY *public = NULL;
    if (size > 0) {
        const unsigned char *at = spki;
        public = d2i_PUBKEY(NULL, &at, size);
    }
    OPENSSL_free(spki);
    return held(public, false);
}

/* SPKI's PEM, `PUBLIC KEY`, or PKCS#8's, `PRIVATE KEY`, with no passphrase. */
SlString *sl_openssl_pem(const SlString *der, bool private) {
    EVP_PKEY *key = private ? private_key(der) : public_key(der);
    BIO *out = BIO_new(BIO_s_mem());
    SlString *text = NULL;
    if (key && out && (private ? PEM_write_bio_PKCS8PrivateKey(out, key, NULL, NULL, 0, NULL, NULL) : PEM_write_bio_PUBKEY(out, key)) == 1) {
        char *at = NULL;
        long size = BIO_get_mem_data(out, &at);
        if (size > 0) text = sl_string_copy(at, size);
    }
    /* A private key's PEM was in this buffer, so it's wiped before it goes back. */
    if (out && private) {
        char *at = NULL;
        long size = BIO_get_mem_data(out, &at);
        if (size > 0) OPENSSL_cleanse(at, (size_t)size);
    }
    BIO_free(out);
    EVP_PKEY_free(key);
    ERR_clear_error();
    return text;
}

/* A JWS has `R || S` at the curve's size, RFC 7518 3.4, and OpenSSL wants DER. Returns what to free, or NULL. */
static unsigned char *p256_der(const SlString *signature, int *size) {
    unsigned char *der = NULL;
    ECDSA_SIG *both = ECDSA_SIG_new();
    BIGNUM *r = BN_bin2bn((const unsigned char *)signature->bytes, P256_SIDE, NULL);
    BIGNUM *s = BN_bin2bn((const unsigned char *)signature->bytes + P256_SIDE, P256_SIDE, NULL);
    if (both && r && s && ECDSA_SIG_set0(both, r, s) == 1) {
        r = s = NULL; /* they're `both`'s now */
        *size = i2d_ECDSA_SIG(both, &der);
        if (*size <= 0) der = NULL;
    }
    BN_free(r);
    BN_free(s);
    ECDSA_SIG_free(both);
    return der;
}

/* Sets up `digest` for one of the four schemes. RFC 7518 3.5: PSS uses MGF1 with the same hash, which is what it defaults to, and a salt the size of that hash. */
static bool ready(EVP_MD_CTX *digest, int64_t scheme, EVP_PKEY *key, bool signing) {
    EVP_PKEY_CTX *options = NULL;
    const EVP_MD *hash = scheme == EDDSA ? NULL : EVP_sha256();
    if ((signing ? EVP_DigestSignInit(digest, &options, hash, NULL, key) : EVP_DigestVerifyInit(digest, &options, hash, NULL, key)) != 1) return false;
    return scheme != PS256 || (EVP_PKEY_CTX_set_rsa_padding(options, RSA_PKCS1_PSS_PADDING) == 1 && EVP_PKEY_CTX_set_rsa_pss_saltlen(options, RSA_PSS_SALTLEN_DIGEST) == 1);
}

/* 0 if it's good, -1 if it isn't, and otherwise the length a signature from this key has, which this one doesn't. The caller has checked the key's kind. */
int64_t sl_openssl_verify(int64_t scheme, const SlString *der, const SlString *message, const SlString *signature) {
    EVP_PKEY *key = public_key(der);
    int64_t want = scheme == ES256 ? P256_SIGNATURE : scheme == EDDSA ? ED25519_SIGNATURE : key ? EVP_PKEY_get_size(key) : 0;
    int64_t said = -1;
    if (key && signature->len != want) {
        said = want;
    } else if (key) {
        EVP_MD_CTX *digest = EVP_MD_CTX_new();
        unsigned char *der_signature = NULL;
        const unsigned char *checked = (const unsigned char *)signature->bytes;
        int checked_size = (int)signature->len;
        if (scheme == ES256) checked = der_signature = p256_der(signature, &checked_size);
        /* 1 is the only yes; below 0 means it couldn't tell. */
        if (digest && checked && ready(digest, scheme, key, false) && EVP_DigestVerify(digest, checked, (size_t)checked_size, (const unsigned char *)message->bytes, (size_t)message->len) == 1) said = 0;
        OPENSSL_free(der_signature);
        EVP_MD_CTX_free(digest);
    }
    EVP_PKEY_free(key);
    ERR_clear_error();
    return said;
}

/* ES256's comes out as `R || S`, as a JWS has it. NULL only if OpenSSL fails, as the caller has checked the key's kind. */
SlString *sl_openssl_sign(int64_t scheme, const SlString *der, const SlString *message) {
    EVP_PKEY *key = private_key(der);
    EVP_MD_CTX *digest = EVP_MD_CTX_new();
    SlString *out = NULL;
    size_t size = 0;
    if (key && digest && ready(digest, scheme, key, true) && EVP_DigestSign(digest, NULL, &size, (const unsigned char *)message->bytes, (size_t)message->len) == 1) {
        unsigned char *signature = OPENSSL_malloc(size);
        if (signature && EVP_DigestSign(digest, signature, &size, (const unsigned char *)message->bytes, (size_t)message->len) == 1) {
            if (scheme != ES256) {
                out = sl_string_copy((const char *)signature, (int64_t)size);
            } else {
                const unsigned char *at = signature;
                ECDSA_SIG *both = d2i_ECDSA_SIG(NULL, &at, (long)size);
                unsigned char raw[P256_SIGNATURE];
                if (both && BN_bn2binpad(ECDSA_SIG_get0_r(both), raw, P256_SIDE) == P256_SIDE && BN_bn2binpad(ECDSA_SIG_get0_s(both), raw + P256_SIDE, P256_SIDE) == P256_SIDE) {
                    out = sl_string_copy((const char *)raw, P256_SIGNATURE);
                }
                ECDSA_SIG_free(both);
            }
        }
        OPENSSL_free(signature);
    }
    EVP_MD_CTX_free(digest);
    EVP_PKEY_free(key);
    ERR_clear_error();
    return out;
}

/* OpenSSL takes an `int` at a time. */
enum { GCM_PIECE = 1 << 30 };

static bool gcm_through(EVP_CIPHER_CTX *ctx, bool sealing, unsigned char *out, const unsigned char *in, int64_t len) {
    for (int64_t done = 0; done < len; done += GCM_PIECE) {
        int piece = (int)(len - done < GCM_PIECE ? len - done : GCM_PIECE), wrote = 0;
        if ((sealing ? EVP_EncryptUpdate(ctx, out + done, &wrote, in + done, piece) : EVP_DecryptUpdate(ctx, out + done, &wrote, in + done, piece)) != 1) return false;
    }
    return true;
}

static bool gcm_associated(EVP_CIPHER_CTX *ctx, bool sealing, const SlString *associated) {
    for (int64_t done = 0; done < associated->len; done += GCM_PIECE) {
        int piece = (int)(associated->len - done < GCM_PIECE ? associated->len - done : GCM_PIECE), wrote = 0;
        const unsigned char *in = (const unsigned char *)associated->bytes + done;
        if ((sealing ? EVP_EncryptUpdate(ctx, NULL, &wrote, in, piece) : EVP_DecryptUpdate(ctx, NULL, &wrote, in, piece)) != 1) return false;
    }
    return true;
}

/* A random 96-bit nonce, then the ciphertext, then the 16-byte tag. With a random nonce, one key is good for about 2^32 boxes (NIST SP 800-38D 8.3). NULL if
 * there were no random bytes to be had. */
SlString *sl_openssl_seal(const SlString *key, const SlString *plain, const SlString *associated) {
    if (key->len != GCM_KEY) return NULL;
    int64_t size = GCM_NONCE + plain->len + GCM_TAG;
    unsigned char *out = sl_buf_alloc((size_t)size + 1);
    EVP_CIPHER_CTX *ctx = EVP_CIPHER_CTX_new();
    int wrote = 0;
    bool done = ctx && RAND_bytes(out, GCM_NONCE) == 1 && EVP_EncryptInit_ex(ctx, EVP_aes_256_gcm(), NULL, (const unsigned char *)key->bytes, out) == 1 &&
                gcm_associated(ctx, true, associated) && gcm_through(ctx, true, out + GCM_NONCE, (const unsigned char *)plain->bytes, plain->len) &&
                EVP_EncryptFinal_ex(ctx, out + GCM_NONCE + plain->len, &wrote) == 1 && EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_GET_TAG, GCM_TAG, out + GCM_NONCE + plain->len) == 1;
    EVP_CIPHER_CTX_free(ctx);
    ERR_clear_error();
    if (!done) {
        sl_buf_free(out);
        return NULL;
    }
    out[size] = 0;
    return sl_string_take((char *)out, size);
}

/* What was sealed, or NULL for anything that didn't come from `seal` with this key and these associated bytes, unchanged. Nothing it decrypted is kept then. */
SlString *sl_openssl_open(const SlString *key, const SlString *sealed, const SlString *associated) {
    if (key->len != GCM_KEY || sealed->len < GCM_NONCE + GCM_TAG) return NULL;
    const unsigned char *nonce = (const unsigned char *)sealed->bytes, *cipher = nonce + GCM_NONCE;
    int64_t size = sealed->len - GCM_NONCE - GCM_TAG;
    unsigned char tag[GCM_TAG];
    memcpy(tag, cipher + size, GCM_TAG);
    unsigned char *out = sl_buf_alloc((size_t)size + 1);
    EVP_CIPHER_CTX *ctx = EVP_CIPHER_CTX_new();
    int wrote = 0;
    bool good = ctx && EVP_DecryptInit_ex(ctx, EVP_aes_256_gcm(), NULL, (const unsigned char *)key->bytes, nonce) == 1 && gcm_associated(ctx, false, associated) &&
                gcm_through(ctx, false, out, cipher, size) && EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_SET_TAG, GCM_TAG, tag) == 1 && EVP_DecryptFinal_ex(ctx, out + size, &wrote) == 1;
    EVP_CIPHER_CTX_free(ctx);
    ERR_clear_error();
    if (!good) {
        OPENSSL_cleanse(out, (size_t)size);
        sl_buf_free(out);
        return NULL;
    }
    out[size] = 0;
    return sl_string_take((char *)out, size);
}

/* Where an Argon2id hash is made: on the blocking pool in a program with tasks, which mustn't touch the program's objects, so it writes here and the task reads it
 * after. */
typedef struct {
    unsigned char *hash;
    size_t size;
} Argon2;

void *sl_openssl_argon2_new(int64_t size) {
    Argon2 *job = calloc(1, sizeof *job);
    if (!job || !(job->hash = calloc(1, (size_t)size))) abort();
    job->size = (size_t)size;
    return job;
}

void sl_openssl_argon2_free(void *handle) {
    Argon2 *job = handle;
    OPENSSL_cleanse(job->hash, job->size);
    free(job->hash);
    free(job);
}

/* RFC 9106's Argon2id, version 0x13, with `memory` in KiB. One thread, whatever `lanes` says, as the pool has others to run. False if OpenSSL won't, which is
 * only for parameters the caller has already refused, or no memory. */
bool sl_openssl_argon2(void *handle, const SlString *password, const SlString *salt, int64_t memory, int64_t passes, int64_t lanes) {
    Argon2 *job = handle;
    EVP_KDF *kdf = EVP_KDF_fetch(NULL, "ARGON2ID", NULL);
    EVP_KDF_CTX *ctx = kdf ? EVP_KDF_CTX_new(kdf) : NULL;
    uint32_t m = (uint32_t)memory, t = (uint32_t)passes, p = (uint32_t)lanes, threads = 1, version = 0x13;
    OSSL_PARAM params[] = {
        OSSL_PARAM_construct_octet_string(OSSL_KDF_PARAM_PASSWORD, (void *)password->bytes, (size_t)password->len),
        OSSL_PARAM_construct_octet_string(OSSL_KDF_PARAM_SALT, (void *)salt->bytes, (size_t)salt->len),
        OSSL_PARAM_construct_uint32(OSSL_KDF_PARAM_ITER, &t),
        OSSL_PARAM_construct_uint32(OSSL_KDF_PARAM_ARGON2_MEMCOST, &m),
        OSSL_PARAM_construct_uint32(OSSL_KDF_PARAM_ARGON2_LANES, &p),
        OSSL_PARAM_construct_uint32(OSSL_KDF_PARAM_THREADS, &threads),
        OSSL_PARAM_construct_uint32(OSSL_KDF_PARAM_ARGON2_VERSION, &version),
        OSSL_PARAM_construct_end(),
    };
    bool done = ctx && EVP_KDF_derive(ctx, job->hash, job->size, params) == 1;
    EVP_KDF_CTX_free(ctx);
    EVP_KDF_free(kdf);
    ERR_clear_error();
    return done;
}

SlString *sl_openssl_argon2_hash(void *handle) {
    Argon2 *job = handle;
    return sl_string_copy((const char *)job->hash, (int64_t)job->size);
}
