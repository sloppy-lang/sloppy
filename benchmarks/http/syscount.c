/*
 * Counts a program's system calls, in all its threads and children, the way `strace -c -f` would, since strace isn't on this machine.
 * It stops the program twice per system call, so it runs far slower than it does otherwise. Use it on a short separate run, and never
 * while measuring. With the server slowed down, more of its connections are ready at each epoll_wait, so per-request counts of epoll_wait
 * are a little lower than they'd be at full speed.
 *
 *   syscount OUTFILE -- COMMAND...      writes "count name" lines to OUTFILE when it gets SIGINT or the command exits
 */
#define _GNU_SOURCE
#include <errno.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ptrace.h>
#include <sys/syscall.h>
#include <sys/user.h>
#include <sys/wait.h>
#include <unistd.h>

#define MAX_SYSCALLS 1024
#define MAX_TASKS 65536
static uint64_t counts[MAX_SYSCALLS];
static unsigned char in_syscall[MAX_TASKS * 8];
static volatile sig_atomic_t finishing;

static void on_signal(int sig) {
    (void)sig;
    finishing = 1;
}

static const char *name_of(long nr) {
    switch (nr) {
#define NAME(n) case SYS_##n: return #n;
        NAME(read) NAME(write) NAME(readv) NAME(writev) NAME(recvfrom) NAME(sendto) NAME(recvmsg) NAME(sendmsg) NAME(sendmmsg) NAME(recvmmsg)
        NAME(epoll_wait) NAME(epoll_pwait) NAME(epoll_pwait2) NAME(epoll_ctl) NAME(poll) NAME(ppoll) NAME(pselect6) NAME(select)
        NAME(futex) NAME(sched_yield) NAME(nanosleep) NAME(clock_nanosleep) NAME(clock_gettime) NAME(gettimeofday) NAME(time)
        NAME(mmap) NAME(munmap) NAME(mprotect) NAME(madvise) NAME(brk) NAME(mremap)
        NAME(accept) NAME(accept4) NAME(close) NAME(setsockopt) NAME(getsockopt) NAME(getsockname) NAME(getpeername) NAME(shutdown)
        NAME(rt_sigaction) NAME(rt_sigprocmask) NAME(rt_sigreturn) NAME(sigaltstack) NAME(tgkill) NAME(getpid) NAME(gettid) NAME(getrandom)
        NAME(io_uring_enter) NAME(timerfd_settime) NAME(eventfd2) NAME(clone) NAME(clone3) NAME(fcntl) NAME(ioctl) NAME(openat) NAME(statx)
#undef NAME
    default: return NULL;
    }
}

int main(int argc, char **argv) {
    if (argc < 4 || strcmp(argv[2], "--") != 0) {
        fprintf(stderr, "usage: syscount OUTFILE -- COMMAND...\n");
        return 2;
    }
    pid_t child = fork();
    if (child == 0) {
        ptrace(PTRACE_TRACEME, 0, 0, 0);
        raise(SIGSTOP);
        execvp(argv[3], argv + 3);
        perror(argv[3]);
        _exit(127);
    }
    struct sigaction action = {.sa_handler = on_signal};
    sigaction(SIGINT, &action, NULL);
    sigaction(SIGTERM, &action, NULL);
    int status;
    waitpid(child, &status, 0);
    ptrace(PTRACE_SETOPTIONS, child, 0, PTRACE_O_TRACESYSGOOD | PTRACE_O_TRACECLONE | PTRACE_O_TRACEFORK | PTRACE_O_TRACEVFORK | PTRACE_O_TRACEEXEC | PTRACE_O_EXITKILL);
    ptrace(PTRACE_SYSCALL, child, 0, 0);

    long live = 1;
    while (live > 0 && !finishing) {
        pid_t task = waitpid(-1, &status, __WALL);
        if (task < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (WIFEXITED(status) || WIFSIGNALED(status)) {
            live--;
            continue;
        }
        int deliver = 0;
        if (WIFSTOPPED(status)) {
            int sig = WSTOPSIG(status);
            int event = status >> 16;
            if (sig == (SIGTRAP | 0x80)) {
                size_t slot = (size_t)task % sizeof in_syscall;
                if (!in_syscall[slot]) {
                    struct user_regs_struct regs;
                    if (ptrace(PTRACE_GETREGS, task, 0, &regs) == 0 && regs.orig_rax < MAX_SYSCALLS) counts[regs.orig_rax]++;
                }
                in_syscall[slot] ^= 1;
            } else if (event == PTRACE_EVENT_CLONE || event == PTRACE_EVENT_FORK || event == PTRACE_EVENT_VFORK) {
                live++;
            } else if (event == PTRACE_EVENT_EXEC || event != 0) {
                /* nothing to pass on */
            } else if (sig == SIGSTOP) {
                /* a new task's first stop */
                in_syscall[(size_t)task % sizeof in_syscall] = 0;
            } else {
                deliver = sig;
            }
        }
        ptrace(PTRACE_SYSCALL, task, 0, deliver);
    }

    FILE *out = fopen(argv[1], "w");
    if (!out) return 1;
    for (long i = 0; i < MAX_SYSCALLS; i++) {
        if (counts[i] == 0) continue;
        const char *name = name_of(i);
        if (name) fprintf(out, "%llu %s\n", (unsigned long long)counts[i], name);
        else fprintf(out, "%llu syscall_%ld\n", (unsigned long long)counts[i], i);
    }
    fclose(out);
    /* PTRACE_O_EXITKILL takes everything it's tracing with it. */
    kill(child, SIGKILL);
    return 0;
}
