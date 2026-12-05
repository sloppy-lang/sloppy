#ifndef JWT_TEST_SIGN_H
#define JWT_TEST_SIGN_H

/* The base64url of a signature over `input`, by the private key in that PEM file, and "" if it can't. `alg` is one a JWS could name, and HS256 uses all of the file as its secret. */
char *jwt_test_sign(const char *alg, const char *pem, const char *input);

#endif
