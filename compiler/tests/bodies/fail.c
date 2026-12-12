/* What tests/bodies/test.sh preloads to see a refused allocation answered: malloc and realloc of exactly BODIES_FAIL_SIZE bytes fail, as they would with no memory
 * left, and every other size is glibc's own. */
#include <errno.h>
#include <stdlib.h>

extern void *__libc_malloc(size_t size);
extern void *__libc_realloc(void *p, size_t size);

static size_t fail_size(void) {
    static size_t size = (size_t)-1;
    if (size == (size_t)-1) {
        const char *set = getenv("BODIES_FAIL_SIZE");
        size = set ? strtoull(set, NULL, 10) : 0;
    }
    return size;
}

void *malloc(size_t size) {
    if (size && size == fail_size()) {
        errno = ENOMEM;
        return NULL;
    }
    return __libc_malloc(size);
}

void *realloc(void *p, size_t size) {
    if (size && size == fail_size()) {
        errno = ENOMEM;
        return NULL;
    }
    return __libc_realloc(p, size);
}
