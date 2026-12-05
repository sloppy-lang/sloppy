// A raw TCP client for testing the server from the same process, on the same scheduler, plus the parser's fuzzers.
#ifndef HTTP_CLIENT_H
#define HTTP_CLIENT_H
#include <stdint.h>

typedef struct Client Client;
Client *client_connect(int64_t port);
void client_send(Client *c, const char *text);
void client_send_nul(Client *c);
void client_send_byte(Client *c, int64_t byte); // for what a string can't hold
void client_finish_sending(Client *c);
const char *client_read_all(Client *c, int64_t timeout_ms); // until the server closes, or the time is up
const char *client_read_some(Client *c, int64_t bytes, int64_t timeout_ms); // until that many bytes, or the time is up
void client_close(Client *c);
void client_reset(Client *c); // closes with an RST, as a client that crashed would
const char *client_exchange(int64_t port, const char *request);
int64_t client_now_ms(void);
void client_spin_ms(int64_t ms); // keeps the scheduler busy, as a handler that computes something would

// A flood of connections, all in the listener's backlog before anything can run, each with a request to `/mark` already sent.
void client_flood(int64_t port, int64_t connections);
int64_t client_flood_refused(void); // how many have been turned away with a 503
void client_flood_close(void);
void client_mark(void); // what `/mark` calls
int64_t client_marks(void);
int64_t client_backlog_at_first_mark(void);


// Both return how many inputs were bad, and fill in how many of the good ones were accepted and rejected.
int64_t fuzz_parser(int64_t seed, int64_t iterations);
int64_t fuzz_dechunk(int64_t seed, int64_t iterations); // chunked bodies, whole and in pieces, which have to come out the same
int64_t fuzz_socket(int64_t port, int64_t seed, int64_t iterations);
int64_t fuzz_accepted(void);
int64_t fuzz_rejected(void);
#endif
