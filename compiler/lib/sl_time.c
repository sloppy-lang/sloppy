#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "sl_time.h"

#ifdef __wasi__
#define tzset() ((void)0) /* WASI has no time zones of its own: the system's is UTC */
#endif

/* The runtime's, as `sloppy.h` declares them: what a `time.TestClock` holds the clock at, if a test is holding it. */
int64_t sl_clock_held(void);
void sl_clock_hold(int64_t nanos);

void sl_time_hold(int64_t nanos) { sl_clock_hold(nanos); }

int64_t sl_time_now_nanos(void) {
    int64_t held = sl_clock_held();
    if (held != INT64_MIN) return held;
    struct timespec now;
    clock_gettime(CLOCK_REALTIME, &now);
    return (int64_t)now.tv_sec * 1000000000 + now.tv_nsec;
}

/* The monotonic clock, which no change to the system's time moves, unless a test is holding the clock: then it's that, as `Now` is. */
int64_t sl_time_steady_nanos(void) {
    int64_t held = sl_clock_held();
    if (held != INT64_MIN) return held;
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (int64_t)now.tv_sec * 1000000000 + now.tv_nsec;
}

/*
 * The system's zone comes from libc, through localtime_r, as libc knows what a plain /etc/localtime means and sees it change. The runtime's `sl_zone_lock` guards that,
 * and `log` takes it too. libc knows only one zone at a time, and the only way to ask it about another is to change TZ, which every thread sees, so any other zone is
 * read from its file, further down.
 */

static void copy_id(char *out, size_t size, const char *from) {
    const char *in_database = strstr(from, "zoneinfo/");
    snprintf(out, size, "%s", in_database ? in_database + strlen("zoneinfo/") : from);
}

/* TZ if set, where a leading ":" is ignored and an empty TZ means UTC, as libc reads it. Otherwise whatever /etc/localtime links to.
 * If that's a plain copy the name is unknowable, so it's "local", which still works. With neither, as in an empty image, libc uses UTC. */
static void system_id(char *out, size_t size) {
    const char *tz = getenv("TZ");
    if (tz) {
        copy_id(out, size, *tz == 0 ? "UTC" : *tz == ':' ? tz + 1 : tz);
        return;
    }
    char link[512];
    ssize_t n = readlink("/etc/localtime", link, sizeof link - 1);
    if (n > 0) {
        link[n] = 0;
        if (strstr(link, "zoneinfo/")) {
            copy_id(out, size, link);
            return;
        }
    }
    snprintf(out, size, access("/etc/localtime", F_OK) == 0 ? "local" : "UTC");
}

static int64_t steady_now(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (int64_t)now.tv_sec * 1000000000 + now.tv_nsec;
}

/* `system_id`, under `sl_zone_lock`. /etc/localtime can change while a program runs, and each look at it is a syscall, so it's looked at again at most once a
 * second. TZ is only memory, so it's read every time. Everything that asks libc about the system's zone asks this first, so it's here that a program made to
 * make a package tells what file that is (`sl_zone_read`). */
static const char *system_now(void) {
    static char from_tz[256], from_link[256];
    static int64_t looked_at;
    static bool looked;
    sl_zone_read();
    if (getenv("TZ")) {
        system_id(from_tz, sizeof from_tz);
        return from_tz;
    }
    const int64_t now = steady_now();
    if (!looked || now - looked_at >= 1000000000) {
        system_id(from_link, sizeof from_link);
        looked_at = now;
        looked = true;
    }
    return from_link;
}

SlString *sl_tz_system_id(void) {
    char id[256];
    sl_zone_lock();
    snprintf(id, sizeof id, "%s", system_now());
    sl_zone_unlock();
    return sl_string_copy_valid(id, (int64_t)strlen(id));
}

/* A name that could be a file in the database. right/ counts leap seconds, which nothing here does. */
static bool could_be_zone(const char *id) { return id[0] != 0 && !strstr(id, "..") && strncmp(id, "right/", 6) != 0; }

/* A day in a POSIX TZ rule: `Mm.w.d`, `Jn`, which doesn't count February 29, or a plain `n` from 0, which does. `at` is when it changes, in seconds after midnight. */
typedef struct ZoneDay {
    char form;
    int month, week, day, at;
} ZoneDay;

/* A zone's file, read once asked for, on a list that only grows and so can be read without a lock. Each zone is a few KB and there are only so many. */
typedef struct Zone {
    struct Zone *next;
    char *id;
    int64_t *times;    /* when each change happens */
    int32_t *offsets;  /* seconds ahead of UTC from then on */
    int64_t count;
    int32_t before;    /* before the first of those */
    bool has_rule;     /* what comes after the last of those, by rule, which is how a file says "and so on" */
    bool has_summer;
    int32_t standard, summer;
    ZoneDay starts, ends;
} Zone;
static _Atomic(Zone *) zones;
static pthread_mutex_t zones_growing = PTHREAD_MUTEX_INITIALIZER;

static uint32_t read_32(const uint8_t *p) { return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3]; }
static uint64_t read_64(const uint8_t *p) { return (uint64_t)read_32(p) << 32 | read_32(p + 4); }
static bool is_digit(char c) { return c >= '0' && c <= '9'; }
static bool is_letter(char c) { return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z'); }

static const char *rule_number(const char *s, int *out) {
    if (!s || !is_digit(*s)) return NULL;
    int n = 0;
    while (is_digit(*s) && n < 100000) n = n * 10 + (*s++ - '0');
    *out = n;
    return s;
}

/* `[+-]hh[:mm[:ss]]`, in seconds. */
static const char *rule_clock(const char *s, int *out) {
    if (!s) return NULL;
    const int sign = *s == '-' ? -1 : 1;
    if (*s == '-' || *s == '+') s++;
    int hours = 0, minutes = 0, seconds = 0;
    s = rule_number(s, &hours);
    if (s && *s == ':') s = rule_number(s + 1, &minutes);
    if (s && *s == ':') s = rule_number(s + 1, &seconds);
    *out = sign * (hours * 3600 + minutes * 60 + seconds);
    return s;
}

/* `EST` or `<+03>`. */
static const char *rule_name(const char *s) {
    if (*s == '<') {
        while (*s && *s != '>') s++;
        return *s ? s + 1 : NULL;
    }
    const char *from = s;
    while (is_letter(*s)) s++;
    return s - from >= 3 ? s : NULL;
}

static const char *rule_day(const char *s, ZoneDay *d) {
    d->at = 2 * 3600;
    d->form = *s == 'M' || *s == 'J' ? *s++ : 'n';
    s = rule_number(s, d->form == 'M' ? &d->month : &d->day);
    if (d->form == 'M') {
        if (!s || *s != '.' || !(s = rule_number(s + 1, &d->week)) || *s != '.' || !(s = rule_number(s + 1, &d->day))) return NULL;
        if (d->month < 1 || d->month > 12 || d->week < 1 || d->week > 5 || d->day > 6) return NULL;
    }
    if (s && *s == '/') s = rule_clock(s + 1, &d->at);
    return s;
}

/* `std offset [dst [offset] [,start[/time],end[/time]]]`, whose offsets count west of UTC. */
static bool read_rule(Zone *z, const char *s) {
    int west = 0;
    if (!(s = rule_name(s)) || !(s = rule_clock(s, &west))) return false;
    z->standard = -west;
    if (!*s) return true;
    if (!(s = rule_name(s))) return false;
    z->summer = z->standard + 3600;
    if (*s && *s != ',') {
        if (!(s = rule_clock(s, &west))) return false;
        z->summer = -west;
    }
    if (!*s) s = ",M3.2.0,M11.1.0"; /* what POSIX says to assume, and files always say */
    if (*s != ',' || !(s = rule_day(s + 1, &z->starts)) || *s != ',' || !(s = rule_day(s + 1, &z->ends))) return false;
    z->has_summer = true;
    return true;
}

/* Lengths after the head of each block in a TZif file, RFC 9636. A version 1 block has 4-byte times, and only comes first in a later file so that old readers have something. */
static size_t block_size(const uint8_t *p, size_t time_size) {
    const size_t is_ut = read_32(p + 20), is_std = read_32(p + 24), leaps = read_32(p + 28), times = read_32(p + 32), types = read_32(p + 36), chars = read_32(p + 40);
    return times * time_size + times + types * 6 + chars + leaps * (time_size + 4) + is_std + is_ut;
}

static void read_zone(Zone *z, const uint8_t *p, size_t n) {
    enum { HEAD = 44 };
    if (n < HEAD || memcmp(p, "TZif", 4) != 0) return;
    size_t time_size = 4;
    if (p[4] >= '2') {
        const size_t first = HEAD + block_size(p, 4);
        if (n < first + HEAD || memcmp(p + first, "TZif", 4) != 0) return;
        p += first;
        n -= first;
        time_size = 8;
    }
    const size_t body = block_size(p, time_size);
    if (n < HEAD + body) return;
    const size_t times = read_32(p + 32), types = read_32(p + 36);
    const uint8_t *at = p + HEAD, *which = at + times * time_size, *type = which + times;
    if (types == 0) return;
    z->before = (int32_t)read_32(type);
    z->times = malloc((times + 1) * sizeof *z->times);
    z->offsets = malloc((times + 1) * sizeof *z->offsets);
    if (!z->times || !z->offsets) abort();
    for (size_t i = 0; i < times; i++) {
        if (which[i] >= types) return;
        z->times[i] = time_size == 8 ? (int64_t)read_64(at + i * 8) : (int32_t)read_32(at + i * 4);
        z->offsets[i] = (int32_t)read_32(type + which[i] * (size_t)6);
    }
    z->count = (int64_t)times;
    /* After the last block, between line breaks. */
    const size_t footer = HEAD + body;
    if (time_size != 8 || footer >= n || p[footer] != '\n') return;
    const uint8_t *end = memchr(p + footer + 1, '\n', n - footer - 1);
    if (!end || end == p + footer + 1 || end - (p + footer + 1) >= 128) return;
    char rule[128];
    memcpy(rule, p + footer + 1, (size_t)(end - (p + footer + 1)));
    rule[end - (p + footer + 1)] = 0;
    z->has_rule = read_rule(z, rule);
}

static const Zone *zone_found(const char *id) {
    for (const Zone *z = atomic_load(&zones); z; z = z->next) {
        if (strcmp(z->id, id) == 0) return z;
    }
    return NULL;
}

/* The zone with that name in the database, read from its file the first time, or NULL if there's no such file. A miss isn't kept, as a name can come from
 * anyone. libc quietly treats an unknown zone as UTC, so the "TZif" those files start with is what says it's one. */
static const Zone *zone_named(const char *id) {
    const Zone *known = zone_found(id);
    if (known || !could_be_zone(id)) return known;
    pthread_mutex_lock(&zones_growing);
    known = zone_found(id);
    if (known) {
        pthread_mutex_unlock(&zones_growing);
        return known;
    }
    const char *dir = getenv("TZDIR");
    char path[1024];
    snprintf(path, sizeof path, "%s/%s", dir ? dir : "/usr/share/zoneinfo", id);
    if (sl_test_reads) sl_test_reads(path, (int64_t)strlen(path));
    FILE *f = fopen(path, "rb");
    enum { MOST = 1 << 20 };
    uint8_t *text = f ? malloc(MOST) : NULL;
    const size_t got = text ? fread(text, 1, MOST, f) : 0;
    if (f) fclose(f);
    Zone *z = NULL;
    if (got >= 4 && memcmp(text, "TZif", 4) == 0) {
        z = calloc(1, sizeof *z);
        if (!z) abort();
        z->id = strdup(id);
        if (!z->id) abort();
        read_zone(z, text, got);
        z->next = atomic_load(&zones);
        atomic_store(&zones, z);
    }
    free(text);
    pthread_mutex_unlock(&zones_growing);
    return z;
}

/* libc reads the system's zone the first time it's asked, and again if it changes. */
static _Atomic bool system_read;

static bool is_system(const char *id) {
    sl_zone_lock();
    const bool same = strcmp(id, system_now()) == 0;
    sl_zone_unlock();
    return same;
}

/* Whether an offset in this zone needs nothing read. Otherwise `sl_tz_load` reads it, on the blocking pool in a program with tasks. A zone that's been read
 * is ready, as the system's zone is too once it's been loaded. */
bool sl_tz_ready(const SlString *zone) {
    const char *id = zone->bytes;
    if (strcmp(id, "UTC") == 0 || zone_found(id)) return true;
    return is_system(id) && atomic_load(&system_read);
}

/* Whether the database has this zone, from what's been read. */
bool sl_tz_in_database(const SlString *zone) { return strcmp(zone->bytes, "UTC") == 0 || zone_found(zone->bytes) != NULL; }

/* Whether the database has this zone, reading its file if not yet read, and having libc read the system's zone if it's that one. */
bool sl_tz_load(const SlString *zone) {
    const char *id = zone->bytes;
    if (strcmp(id, "UTC") == 0) return true; /* even without a zone database, as in a small container */
    if (is_system(id) && !atomic_load(&system_read)) {
        sl_zone_lock();
        tzset();
        const time_t now = time(NULL);
        struct tm parts;
        localtime_r(&now, &parts);
        atomic_store(&system_read, true);
        sl_zone_unlock();
    }
    return zone_named(id) != NULL;
}

/* The count of days since 1970 for a date, and the year a day falls in, by Howard Hinnant's algorithms. */
static int64_t days_of(int64_t year, int month, int day) {
    year -= month <= 2;
    const int64_t era = (year >= 0 ? year : year - 399) / 400, of_era = year - era * 400;
    const int64_t of_year = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1;
    return era * 146097 + of_era * 365 + of_era / 4 - of_era / 100 + of_year - 719468;
}

static int64_t year_of(int64_t seconds) {
    int64_t day = seconds / 86400;
    if (seconds % 86400 < 0) day--;
    day += 719468;
    const int64_t era = (day >= 0 ? day : day - 146096) / 146097, of_era = day - era * 146097;
    const int64_t years = (of_era - of_era / 1460 + of_era / 36524 - of_era / 146096) / 365;
    const int64_t of_year = of_era - (365 * years + years / 4 - years / 100);
    const int64_t shifted_month = (5 * of_year + 2) / 153;
    return years + era * 400 + (shifted_month >= 10);
}

/* When that day comes in that year, as seconds since 1970, on a clock that's `ahead` of UTC. */
static int64_t rule_moment(const ZoneDay *d, int64_t year, int ahead) {
    int64_t day;
    const bool leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0);
    if (d->form == 'M') {
        const int64_t first = days_of(year, d->month, 1);
        const int64_t next = d->month == 12 ? days_of(year + 1, 1, 1) : days_of(year, d->month + 1, 1);
        const int weekday = (int)(((first + 4) % 7 + 7) % 7);
        day = first + (d->day - weekday + 7) % 7 + (d->week - 1) * 7;
        while (day >= next) day -= 7;
    } else if (d->form == 'J') {
        day = days_of(year, 1, 1) + d->day - 1 + (leap && d->day >= 60 ? 1 : 0);
    } else {
        day = days_of(year, 1, 1) + d->day;
    }
    return day * 86400 + d->at - ahead;
}

static int64_t zone_offset(const Zone *z, int64_t when) {
    if (z->count > 0 && when < z->times[0]) return z->before;
    if (z->count > 0 && when < z->times[z->count - 1]) {
        int64_t low = 0, high = z->count - 1;
        while (high - low > 1) {
            const int64_t middle = low + (high - low) / 2;
            if (when < z->times[middle]) high = middle; else low = middle;
        }
        return z->offsets[low];
    }
    if (!z->has_rule) return z->count > 0 ? z->offsets[z->count - 1] : z->before;
    if (!z->has_summer) return z->standard;
    const int64_t year = year_of(when + z->standard);
    const int64_t starts = rule_moment(&z->starts, year, z->standard), ends = rule_moment(&z->ends, year, z->summer);
    const bool summer = starts < ends ? when >= starts && when < ends : !(when >= ends && when < starts);
    return summer ? z->summer : z->standard;
}

/* Seconds east of UTC, in that zone at that moment. */
int64_t sl_tz_offset_seconds(const SlString *zone, int64_t epoch_seconds) {
    const char *id = zone->bytes;
    if (strcmp(id, "UTC") == 0) return 0;
    sl_zone_lock();
    const char *current = system_now();
    if (strcmp(id, current) != 0) {
        sl_zone_unlock();
        /* Past any year that means anything, where adding to it could overflow an `int`. */
        const int64_t far = INT64_C(1) << 56;
        static const Zone none = {0};
        const Zone *z = zone_named(id);
        return zone_offset(z ? z : &none, epoch_seconds > far ? far : epoch_seconds < -far ? -far : epoch_seconds);
    }
    const time_t when = (time_t)epoch_seconds;
    struct tm parts = {0};
    /* localtime_r doesn't have to look again, and the system's zone can change while a program runs. Without TZ, libc looks at /etc/localtime each time, so
     * that's at most once a second too, unless the zone's name changed. */
    static char told[256];
    static int64_t told_at;
    const int64_t now = steady_now();
    if (getenv("TZ") || strcmp(told, current) != 0 || now - told_at >= 1000000000) {
        tzset();
        snprintf(told, sizeof told, "%s", current);
        told_at = now;
    }
    localtime_r(&when, &parts);
    sl_zone_unlock();
    return parts.tm_gmtoff;
}
