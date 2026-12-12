#include <stdbool.h>
#include <libpq-fe.h>

/* libpq before 18 rejects the token before waiting on the server. */
static inline bool pg_has_oauth(void) {
#ifdef LIBPQ_HAS_PROMPT_OAUTH_DEVICE
    return true;
#else
    return false;
#endif
}
