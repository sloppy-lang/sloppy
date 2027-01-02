/* What std/notify has in C on SQLite. */
#ifndef SL_NOTIFY_SQLITE_H
#define SL_NOTIFY_SQLITE_H
#include "sl_sqlite.h"
bool sl_sqlite_notify_publish(SlSqliteDb *db, const char *channel, const char *payload);
int64_t sl_sqlite_notify_join(void);
void sl_sqlite_notify_leave(int64_t id);
int64_t sl_sqlite_notify_wait(int64_t id, int64_t ms);
const char *sl_sqlite_notify_channel(void);
const char *sl_sqlite_notify_payload(void);
void sl_sqlite_notify_nudge(int64_t id);
int64_t sl_sqlite_notify_pid(void);
int64_t sl_sqlite_notify_mark(SlSqliteDb *db);
void sl_sqlite_notify_cut(SlSqliteDb *db, int64_t mark);
void sl_sqlite_notify_flush(SlSqliteDb *db);
#endif
