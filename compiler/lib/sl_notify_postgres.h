/* What std/notify has in C on PostgreSQL: a connection that only listens. */
#ifndef SL_NOTIFY_POSTGRES_H
#define SL_NOTIFY_POSTGRES_H
#include "sl_pg.h"
bool sl_pg_listen(SlPgDb *db, const char *names, bool on);
int64_t sl_pg_listening(SlPgDb *db, int64_t ms);
int64_t sl_pg_notify_wait(SlPgDb *db, int64_t ms);
const char *sl_pg_notify_channel(void);
const char *sl_pg_notify_payload(void);
double sl_pg_notify_queue(void);
int64_t sl_pg_notify_thread(void);
int64_t sl_pg_notify_fd(SlPgDb *db);
int64_t sl_pg_notify_epoch(SlPgDb *db);
void sl_pg_notify_wake(int64_t thread, int64_t fd, int64_t epoch);
void sl_pg_notify_leave(SlPgDb *db);
int64_t sl_pg_notify_pid(void);
#endif
