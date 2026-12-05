/* What `import std/net` keeps in C. See lib/net.slop. */
#ifndef SL_NET_H
#define SL_NET_H

#include "tasks.h"

typedef struct SlNet SlNet;

/* Each always returns one; `failure` says if it didn't work. */
SlNet *sl_net_connect(const SlString *host, int64_t port, int64_t ns); /* negative `ns` waits as long as it takes */
SlNet *sl_net_connect_unix(const SlString *path, bool abstract); /* Linux's abstract namespace when `abstract` says so */
SlNet *sl_net_listen(const SlString *host, int64_t port);
SlNet *sl_net_accept(SlNet *listener);
SlNet *sl_net_udp(const SlString *host, int64_t port);

void sl_net_free(SlNet *s);
void sl_net_close(SlNet *s);
void sl_net_set_timeout(SlNet *s, int64_t ns); /* the longest each wait can be, or negative for no limit */
SlString *sl_net_failure(SlNet *s); /* NULL if nothing's gone wrong */
int64_t sl_net_port(SlNet *s); /* the one it's bound to */
SlString *sl_net_peer(SlNet *s); /* who's at the other end, as `host:port` */

/* These park the task. NULL means the end or a `failure`. */
SlString *sl_net_read(SlNet *s); /* what's arrived */
SlString *sl_net_read_line(SlNet *s, int64_t max); /* text up to a line break, not included */
SlString *sl_net_read_exactly(SlNet *s, int64_t count);
bool sl_net_write(SlNet *s, const SlString *data);
void sl_net_close_write(SlNet *s);

/* A connection as two halves, one read and one written, each of which any task on any thread can use, one at a time: see the end of sl_net.c. `sl_net_split`
 * leaves the connection with nothing and returns the reading half, and `sl_net_split_writer` gives the other, once. The calls are the ones above, by the same rules.
 *
 * Closing is in two steps, as the other end can only be told once no write is in flight. `sl_net_half_stop` closes a half, or both, to its tasks: calls are
 * refused, and one that's waiting is woken. A read gives up at once. A write that had begun is let finish, a second at a time for as long as the other end takes
 * more, unless it was `both`, which stops it too. `sl_net_half_shut` then tells the other end that nothing more is coming, if the writing half is closed and that's
 * still unsaid, which is what `sl_net_half_unsaid` asks. It's only called by whoever has the writers' turn, which `net.slop` sees to. A half that's freed does both
 * steps. The socket closes once the reading half is closed and the other end has been told. */
SlNet *sl_net_split(SlNet *s); /* NULL if it was split before */
SlNet *sl_net_split_writer(SlNet *reader);
void sl_net_half_free(SlNet *h);
void sl_net_half_stop(SlNet *h, bool both); /* with `both`, the other half too, whatever its task is doing */
void sl_net_half_shut(SlNet *h);
bool sl_net_half_unsaid(SlNet *h);
void sl_net_half_timeout(SlNet *h, int64_t ns);
SlString *sl_net_half_failure(SlNet *h);
SlString *sl_net_half_peer(SlNet *h);
SlString *sl_net_half_read(SlNet *h);
SlString *sl_net_half_read_line(SlNet *h, int64_t max);
SlString *sl_net_half_read_exactly(SlNet *h, int64_t count);
bool sl_net_half_write(SlNet *h, const SlString *data);

bool sl_net_send_to(SlNet *s, const SlString *data, const SlString *host, int64_t port);
SlString *sl_net_receive(SlNet *s);
SlString *sl_net_from_host(SlNet *s); /* of the last `receive` */
int64_t sl_net_from_port(SlNet *s);

/* For `lookup`. */
int64_t sl_net_random(void); /* 32 bits from the system's secure source, or -1 if it has none */
SlString *sl_net_address_bytes(const SlString *text); /* an IPv4 address as 4 bytes or an IPv6 one as 16, or NULL if it isn't one */
SlString *sl_net_address_text(const SlString *bytes); /* 4 or 16 bytes written as an address, or "" */

/* TLS. sl_net_tls.c is the only file that knows about OpenSSL, and a program links it, and libssl, only if it reaches sl_net_tls_config, which is how `net.systemCerts`
 * and `net.caFile` name what to trust. So this file and sl_net.c only see this table, which that file fills in before `main`. Only `ready` parks: each of the others says
 * what it would have to wait for, and sl_net.c waits. Their answers are tls_client.h's. */
enum { SL_NET_TLS_DONE, SL_NET_TLS_WANT_READ, SL_NET_TLS_WANT_WRITE, SL_NET_TLS_EOF, SL_NET_TLS_CUT_SHORT, SL_NET_TLS_FAILED };
typedef struct SlNetTlsOps {
    /* Loads the certificates, off the scheduler, the first time it's asked, by `deadline` or with none if that's 0. False, with `*waited` SL_FD_TIMEOUT or
     * SL_FD_CANCELLED if it didn't finish in time or was cancelled, and with `why` otherwise. */
    bool (*ready)(int64_t config, uint64_t deadline, char *why, size_t room, SlFdWait *waited);
    void *(*open)(int64_t config, int fd, const char *host, bool host_is_ip, char *why, size_t room);
    int (*handshake)(void *session, char *why, size_t room);
    int (*read)(void *session, char *into, size_t room, size_t *got, char *why, size_t why_room);
    int (*write)(void *session, const char *from, size_t len, char *why, size_t room); /* all of it, or it must be called again with the same bytes */
    void (*finish)(void *session); /* says it's over, if that can be said without waiting */
    void (*close)(void *session);
} SlNetTlsOps;
extern const SlNetTlsOps *sl_net_tls_ops;
int64_t sl_net_tls_config(const SlString *ca_file); /* a trust set's number, for sl_net_start_tls. An empty name means the system's certificates. It reads nothing yet */
bool sl_net_start_tls(SlNet *s, int64_t config, const SlString *host); /* parks through the handshake, and says if it failed */

#endif
