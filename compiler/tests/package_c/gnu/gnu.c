#include "gnu.h"
#include <string.h>
#include <sys/socket.h>

// Only with _GNU_SOURCE: `struct ucred`, a strerror_r that gives the text and a basename that leaves its argument alone.
int asked(void) {
#ifdef _GNU_SOURCE
    return 1;
#else
    return 0;
#endif
}
#ifdef _GNU_SOURCE
long credentials(void) { return sizeof(struct ucred); }
const char *reason(int error) {
    static char room[64];
    return strerror_r(error, room, sizeof room);
}
const char *last(const char *path) { return basename(path); }
#endif
