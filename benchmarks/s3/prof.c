/*
 * ../http/prof.c, writing each sample as the file it's in and its offset there, even where a symbol is near, as libc's and libcrypto's internal functions have
 * none and the nearest exported one is the wrong name. run.sh names them. Time in the kernel lands on the instruction after the `syscall` that went in, and
 * a page fault's on the instruction that touched the page.
 *
 *   clang -O2 -shared -fPIC prof.c -ldl -o build/prof.so
 *   PROF_OUT=build/samples.txt LD_PRELOAD=build/prof.so build/bench ...
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/time.h>
#include <ucontext.h>

#define MAX_SAMPLES 4000000
static uintptr_t *samples;
static volatile size_t count;

static void on_tick(int sig, siginfo_t *info, void *context) {
    (void)sig;
    (void)info;
    if (count < MAX_SAMPLES) samples[count++] = (uintptr_t)((ucontext_t *)context)->uc_mcontext.gregs[REG_RIP];
}

__attribute__((constructor)) static void start(void) {
    samples = malloc(MAX_SAMPLES * sizeof(uintptr_t));
    struct sigaction action = {.sa_sigaction = on_tick, .sa_flags = SA_SIGINFO | SA_RESTART};
    sigemptyset(&action.sa_mask);
    sigaction(SIGPROF, &action, NULL);
    struct itimerval every = {{0, 1000}, {0, 1000}}; /* a sample each millisecond of CPU time, user or system */
    setitimer(ITIMER_PROF, &every, NULL);
}

__attribute__((destructor)) static void finish(void) {
    struct itimerval off = {{0, 0}, {0, 0}};
    setitimer(ITIMER_PROF, &off, NULL);
    const char *path = getenv("PROF_OUT");
    FILE *f = fopen(path ? path : "samples.txt", "w");
    if (!f) return;
    for (size_t i = 0; i < count; i++) {
        Dl_info where;
        if (dladdr((void *)samples[i], &where)) {
            fprintf(f, "%s\t%lx\n", where.dli_fname, (unsigned long)(samples[i] - (uintptr_t)where.dli_fbase));
        } else {
            fprintf(f, "?\t%lx\n", (unsigned long)samples[i]);
        }
    }
    fclose(f);
}
