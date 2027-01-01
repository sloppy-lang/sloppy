/* What `import std/time` can't do in Sloppy: reading the clock, and the system's time zone database. */
#ifndef SL_TIME_H
#define SL_TIME_H

#include "sloppy.h"

int64_t sl_time_now_nanos(void);
int64_t sl_time_steady_nanos(void);
void sl_time_hold(int64_t nanos);
SlString *sl_tz_system_id(void);
bool sl_tz_ready(const SlString *zone);
bool sl_tz_in_database(const SlString *zone);
bool sl_tz_load(const SlString *zone);
int64_t sl_tz_offset_seconds(const SlString *zone, int64_t epoch_seconds);

#endif
