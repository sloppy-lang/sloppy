/* Tokens for tests to attack, which `import std/jwt` has no way to make. Everything here is OpenSSL's. */
#include "sign.h"

#include <openssl/bio.h>
#include <openssl/bn.h>
#include <openssl/ec.h>
#include <openssl/evp.h>
#include <openssl/hmac.h>
#include <openssl/pem.h>
#include <openssl/rsa.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>

static char shown[8192];

static char *base64url(const unsigned char *data, size_t size) {
    int length = EVP_EncodeBlock((unsigned char *)shown, data, (int)size);
    while (length > 0 && shown[length - 1] == '=') length--;
    shown[length] = 0;
    for (int i = 0; i < length; i++) {
        if (shown[i] == '+') shown[i] = '-';
        if (shown[i] == '/') shown[i] = '_';
    }
    return shown;
}

/* What the confusion attack does: a public key's own file as an HMAC secret, as a library that believed `alg` would use it. */
static char *hmac(const char *pem, const char *input) {
    static char secret[8192];
    FILE *file = fopen(pem, "r");
    if (!file) return "";
    size_t size = fread(secret, 1, sizeof secret, file);
    fclose(file);
    unsigned char out[32];
    unsigned int out_size = 0;
    if (!HMAC(EVP_sha256(), secret, (int)size, (const unsigned char *)input, strlen(input), out, &out_size)) return "";
    return base64url(out, out_size);
}

char *jwt_test_sign(const char *alg, const char *pem, const char *input) {
    if (strcmp(alg, "HS256") == 0) return hmac(pem, input);
    FILE *file = fopen(pem, "r");
    if (!file) return "";
    EVP_PKEY *key = PEM_read_PrivateKey(file, NULL, NULL, NULL);
    fclose(file);
    if (!key) return "";
    unsigned char signature[2048];
    size_t size = sizeof signature;
    EVP_MD_CTX *digest = EVP_MD_CTX_new();
    EVP_PKEY_CTX *options = NULL;
    bool ok = EVP_DigestSignInit(digest, &options, strcmp(alg, "EdDSA") == 0 ? NULL : EVP_sha256(), NULL, key) == 1;
    if (ok && strncmp(alg, "PS256", 5) == 0) {
        EVP_PKEY_CTX_set_rsa_padding(options, RSA_PKCS1_PSS_PADDING);
        /* `PS256-long` is a signature that PSS itself has no complaint about, and RFC 7518 3.5 does. */
        EVP_PKEY_CTX_set_rsa_pss_saltlen(options, strcmp(alg, "PS256") == 0 ? RSA_PSS_SALTLEN_DIGEST : RSA_PSS_SALTLEN_MAX);
    }
    ok = ok && EVP_DigestSign(digest, signature, &size, (const unsigned char *)input, strlen(input)) == 1;
    EVP_MD_CTX_free(digest);
    EVP_PKEY_free(key);
    if (!ok) return "";
    if (strcmp(alg, "ES256") != 0) return base64url(signature, size);
    const unsigned char *at = signature;
    ECDSA_SIG *both = d2i_ECDSA_SIG(NULL, &at, (long)size);
    if (!both) return "";
    unsigned char joined[64];
    BN_bn2binpad(ECDSA_SIG_get0_r(both), joined, 32);
    BN_bn2binpad(ECDSA_SIG_get0_s(both), joined + 32, 32);
    ECDSA_SIG_free(both);
    return base64url(joined, sizeof joined);
}
