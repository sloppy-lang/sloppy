/*
 * The poor man's profiler, since perf isn't on this machine: LD_PRELOAD it, and it samples the program counter on CPU time, then writes
 * where the samples landed when the program exits normally. Time in the kernel shows up at the system call that went in.
 *
 *   clang -O2 -shared -fPIC prof.c -ldl -o build/prof.so
 *   PROF_OUT=build/samples.txt LD_PRELOAD=build/prof.so build/sloppy-server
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

/* For a program that would otherwise die on SIGTERM without writing anything. */
static void on_term(int sig) {
    (void)sig;
    exit(0);
}

__attribute__((constructor)) static void start(void) {
    samples = malloc(MAX_SAMPLES * sizeof(uintptr_t));
    if (getenv("PROF_EXIT_ON_TERM")) signal(SIGTERM, on_term);
    struct sigaction action = {.sa_sigaction = on_tick, .sa_flags = SA_SIGINFO | SA_RESTART};
    sigemptyset(&action.sa_mask);
    sigaction(SIGPROF, &action, NULL);
    struct itimerval every = {{0, 1000}, {0, 1000}};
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
        if (dladdr((void *)samples[i], &where) && where.dli_sname) {
            fprintf(f, "%s\t%s\n", where.dli_fname, where.dli_sname);
        } else if (dladdr((void *)samples[i], &where)) {
            fprintf(f, "%s\t+0x%lx\n", where.dli_fname, (unsigned long)(samples[i] - (uintptr_t)where.dli_fbase));
        }
    }
    fclose(f);
}
