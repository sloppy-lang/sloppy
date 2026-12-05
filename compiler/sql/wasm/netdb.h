/* WASI's libc has no netdb.h. PostgreSQL's parser includes it for the size of one field in a struct it never uses. */
#define NI_MAXHOST 1025
