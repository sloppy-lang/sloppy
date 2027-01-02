#include <stdbool.h>
#include <stdint.h>

/* A session of libpq's own that listens to `name`. False if it couldn't. */
bool listens_to(const char *url, const char *name);
/* The payload of the next note it hears, until the next call, or NULL if none comes within `ms`. */
const char *next_heard(int64_t ms);
