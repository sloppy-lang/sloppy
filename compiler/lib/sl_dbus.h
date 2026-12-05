/* What `import std/dbus` keeps in C: the socket under a connection, and nothing of the protocol. See lib/dbus.slop. */
#ifndef SL_DBUS_H
#define SL_DBUS_H

#include "tasks.h"

/* A connection is a number so the reading task and the writing task can both be handed one: a task can only capture what can't change.
 * Each holds a reference, and the last `release` closes it. A released or stale number reads as closed. */
int64_t sl_dbus_open(const SlString *path, bool abstract); /* a connected Unix socket, or one whose `failure` says why not; held once */
void sl_dbus_retain(int64_t wire);
void sl_dbus_release(int64_t wire);
SlString *sl_dbus_failure(int64_t wire); /* NULL if nothing's gone wrong, or it only ended */

/* These park the task. NULL or false means the end or a `failure`. */
SlString *sl_dbus_read(int64_t wire, int64_t count); /* exactly that many bytes */
bool sl_dbus_skip(int64_t wire, int64_t count); /* reads that many and discards them */
SlString *sl_dbus_read_line(int64_t wire, int64_t max, int64_t ns); /* text up to `\r\n`, not included, waiting at most `ns` */
bool sl_dbus_write(int64_t wire, const SlString *data);
void sl_dbus_shutdown(int64_t wire); /* both ways, from any task or thread; anything parked on it wakes to the end */

#endif
