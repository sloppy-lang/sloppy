/* How many bytes the program has allocated and not freed, for what a socket keeps after a large message. Under ASan it's ASan's allocator that's asked, and
 * otherwise glibc's, and -1 where neither can say. */
#include <stdint.h>

#include "heap.h"

#if defined(__has_feature)
#if __has_feature(address_sanitizer)
#define HEAP_ASAN 1
#endif
#endif
#if defined(__SANITIZE_ADDRESS__)
#define HEAP_ASAN 1
#endif

#if defined(HEAP_ASAN)
#include <sanitizer/allocator_interface.h>
int64_t heap_in_use(void) { return (int64_t)__sanitizer_get_current_allocated_bytes(); }
#elif defined(__GLIBC__)
#include <malloc.h>
int64_t heap_in_use(void) {
    const struct mallinfo2 m = mallinfo2();
    return (int64_t)(m.uordblks + m.hblkhd);
}
#else
int64_t heap_in_use(void) { return -1; }
#endif
