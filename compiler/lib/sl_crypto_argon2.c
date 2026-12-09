/*
 * Argon2id, for `import std/crypto`'s passwords, from OpenSSL, which has it from 3.2. Only a program that reaches one of these functions builds this and links
 * libcrypto, so with an older OpenSSL, as Ubuntu 24.04's 3.0, only a program that hashes or checks a password doesn't build, and it says why. One built with 3.2
 * and run where libcrypto is older, which has the same name, finds no Argon2id there, and `crypto`'s `argon2id` panics, saying OpenSSL couldn't make the hash.
 */
#include "sl_crypto.h"

#include <openssl/core_names.h>
#include <openssl/crypto.h>
#include <openssl/err.h>
#include <openssl/kdf.h>
#include <openssl/params.h>
#include <stdlib.h>

#ifndef OSSL_KDF_PARAM_ARGON2_MEMCOST
#error "std/crypto's passwords (crypto.hashPassword, crypto.verifyPassword) are Argon2id, which OpenSSL has from 3.2, and this OpenSSL's headers are older: `pkg-config --modversion libcrypto` says which. Install OpenSSL 3.2 or newer, or build where it's there."
#else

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

#endif
