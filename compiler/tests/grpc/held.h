/* What a test of tests/grpc reads of the memory the process holds: the bytes allocated and not freed, as tests/websocket/heap.c says them
 * (ASan's allocator under ASan, and otherwise glibc's), and the most it has held in RAM since `held_peak_reset`, from Linux's /proc. -1
 * where they can't be said. */
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/prctl.h>

#if defined(__has_feature)
#if __has_feature(address_sanitizer)
#define HELD_ASAN 1
#endif
#endif
#if defined(__SANITIZE_ADDRESS__)
#define HELD_ASAN 1
#endif

#if defined(HELD_ASAN)
#include <sanitizer/allocator_interface.h>
static inline int64_t held_now(void) { return (int64_t)__sanitizer_get_current_allocated_bytes(); }
#elif defined(__GLIBC__)
#include <malloc.h>
static inline int64_t held_now(void) {
    const struct mallinfo2 m = mallinfo2();
    return (int64_t)(m.uordblks + m.hblkhd);
}
#else
static inline int64_t held_now(void) { return -1; }
#endif

/* Starts the peak again from what's resident now, as writing 5 to clear_refs does. From here on the process gets no transparent huge pages: with
 * them, the first byte written to 2 MB can make all of it resident, so a peak could be that much more than what was allocated. */
static inline void held_peak_reset(void) {
    prctl(PR_SET_THP_DISABLE, 1, 0, 0, 0);
    FILE *f = fopen("/proc/self/clear_refs", "w");
    if (!f) return;
    fputs("5", f);
    fclose(f);
}

/* The peak resident memory since the last reset, in bytes: VmHWM. */
static inline int64_t held_peak(void) {
    FILE *f = fopen("/proc/self/status", "r");
    if (!f) return -1;
    char line[256];
    long long kb = -1;
    while (fgets(line, sizeof line, f)) {
        if (strncmp(line, "VmHWM:", 6) == 0) {
            sscanf(line + 6, "%lld", &kb);
            break;
        }
    }
    fclose(f);
    return kb < 0 ? -1 : (int64_t)kb * 1024;
}
