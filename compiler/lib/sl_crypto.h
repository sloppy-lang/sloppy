/* What `import std/crypto` keeps in C. See lib/crypto.slop. */
#ifndef SL_CRYPTO_H
#define SL_CRYPTO_H

#include "sloppy.h"

/* In lib/sl_crypto.c, with no OpenSSL. */
SlString *sl_crypto_random(int64_t count); /* NULL if the system won't give any */
SlString *sl_crypto_sha256(const SlString *data);
SlString *sl_crypto_hmac_sha256(const SlString *key, const SlString *message);
SlString *sl_crypto_hkdf_sha256(const SlString *key, const SlString *salt, const SlString *info, int64_t length);
bool sl_crypto_equal(const SlString *a, const SlString *b);
SlString *sl_crypto_sha1(const SlString *data);
SlString *sl_crypto_sha384(const SlString *data);
SlString *sl_crypto_sha512(const SlString *data);
/* A hash here is 0 for SHA-1, 1 for SHA-256, 2 for SHA-384 and 3 for SHA-512. */
SlString *sl_crypto_hmac(int64_t hash, const SlString *key, const SlString *message);
SlString *sl_crypto_hotp(int64_t hash, const SlString *key, int64_t counter, int64_t digits);
/* A hash taken a piece at a time, or with `keyed` an HMAC under `key`. `finish` gives the digest or the tag, once. */
void *sl_crypto_hashing_new(int64_t hash, const SlString *key, bool keyed);
void sl_crypto_hashing_free(void *hashing);
void sl_crypto_hashing_add(void *hashing, const SlString *data);
SlString *sl_crypto_hashing_finish(void *hashing);
/* A file opened once for `hashFile`: why it can't be hashed, or "", how long it was when it was opened, and a run of it from `at` added to a hashing, which is
 * how many bytes there were, 0 at its end, or -1 with `error` saying why. */
/* BLAKE3's 32 bytes, and SHA-3's `size` bytes, 32 or 64, at once or a piece at a time with the hashing functions above. */
SlString *sl_crypto_blake3(const SlString *data);
SlString *sl_crypto_sha3(const SlString *data, int64_t size);
void *sl_crypto_blake3_hashing(void);
void *sl_crypto_sha3_hashing(int64_t size);
void *sl_crypto_file_new(void);
bool sl_crypto_file_open(void *file, const SlString *path);
void sl_crypto_file_free(void *file);
SlString *sl_crypto_file_error(void *file);
int64_t sl_crypto_file_size(void *file);
int64_t sl_crypto_file_hash(void *file, void *hashing, int64_t at, int64_t most);
void *sl_crypto_derived_new(int64_t size);
void sl_crypto_derived_free(void *derived);
void sl_crypto_pbkdf2(void *derived, int64_t hash, const SlString *password, const SlString *salt, int64_t iterations);
SlString *sl_crypto_derived_bytes(void *derived);

/* In lib/sl_crypto_openssl.c, which is built and linked, with libcrypto, only into a program that calls one of these: a `crypto` extern whose name starts with
 * `sl_openssl_` reaches it. A key comes back as a byte for its kind, 1 for Ed25519, 2 for P-256 and 3 for RSA, then its DER, or NULL if it isn't one that's usable
 * here. A scheme is 0 for RS256, 1 for PS256, 2 for ES256 and 3 for EdDSA, as JWS names them. */
SlString *sl_openssl_public_pem(const SlString *pem);
SlString *sl_openssl_private_pem(const SlString *pem);
SlString *sl_openssl_rsa_public(const SlString *modulus, const SlString *exponent);
SlString *sl_openssl_p256_public(const SlString *x, const SlString *y);
SlString *sl_openssl_ed25519_public(const SlString *raw);
SlString *sl_openssl_ed25519_private(const SlString *seed);
SlString *sl_openssl_generate(int64_t kind);
SlString *sl_openssl_public_of(const SlString *der);
SlString *sl_openssl_pem(const SlString *der, bool private);
int64_t sl_openssl_verify(int64_t scheme, const SlString *der, const SlString *message, const SlString *signature);
SlString *sl_openssl_sign(int64_t scheme, const SlString *der, const SlString *message);
SlString *sl_openssl_seal(const SlString *key, const SlString *plain, const SlString *associated);
SlString *sl_openssl_open(const SlString *key, const SlString *sealed, const SlString *associated);
void *sl_openssl_argon2_new(int64_t size);
void sl_openssl_argon2_free(void *job);
bool sl_openssl_argon2(void *job, const SlString *password, const SlString *salt, int64_t memory, int64_t passes, int64_t lanes);
SlString *sl_openssl_argon2_hash(void *job);

#endif
