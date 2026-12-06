/*
 * The C half of `import std/process`: starting a child and moving bytes without holding up the scheduler. Two tasks in process.slop read its output and its
 * error output at once, so a child that fills one pipe while this waits on the other can't stall, and cancelling needs nothing here.
 */
#include "sl_process.h"

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

#ifdef __linux__
#include <sys/epoll.h>
#include <sys/prctl.h>
#include <sys/syscall.h>
#else
#include <sys/event.h>
#endif

extern char **environ;

enum { THEIRS, PIPED, NOTHING, MERGED }; /* MERGED is only for stderr: it goes where stdout goes */
enum { STAGE_DIRECTORY, STAGE_EXEC };
enum { READ_SIZE = 64 * 1024 };

typedef struct Incoming {
    int fd;
    char *bytes;
    size_t from, to, capacity; /* what's unread is from..to */
} Incoming;

struct SlProcess {
    char **argv, **sets;
    int argc, set_count;
    char *dir;
    pid_t pid; /* 0 before it starts and once it's been waited for */
    void (*in_child)(void); /* for a group of its own: what's done in the child before it runs anything, or NULL */
    pid_t to; /* what a signal is sent to: its pid, or with a group and a guard, the group's, negative. It stays after it's been waited for */
    pid_t guard;
    void (*free_more)(SlProcess *); /* for what only some children have, so a program without them doesn't have the code */
    int in, pidfd, code;
    int either, last; /* what `read_either` waits on while both outputs are open, or -1, and which it read last: 1 for stdout, 2 for stderr, 0 for neither yet */
    Incoming out[2];
    SlString *failure;
};

/* A program can be started with SIGCHLD ignored, which it inherits through exec. Then no child can be waited for. */
__attribute__((constructor)) static void children_can_be_waited_for(void) { signal(SIGCHLD, SIG_DFL); }

static char *c_text(const SlString *s) {
    char *text = malloc((size_t)s->len + 1);
    if (!text) sl_panic("process", "out of memory");
    memcpy(text, s->bytes, (size_t)s->len);
    text[s->len] = 0;
    return text;
}

static void add_text(char ***list, int *count, char *text) {
    char **grown = realloc(*list, sizeof(char *) * (size_t)(*count + 2));
    if (!grown) sl_panic("process", "out of memory");
    grown[(*count)++] = text;
    grown[*count] = NULL;
    *list = grown;
}

SlProcess *sl_process_new(void) {
    SlProcess *p = calloc(1, sizeof *p);
    if (!p) sl_panic("process", "out of memory");
    p->in = p->pidfd = p->out[0].fd = p->out[1].fd = p->either = -1;
    return p;
}

void sl_process_arg(SlProcess *p, const SlString *arg) { add_text(&p->argv, &p->argc, c_text(arg)); }

void sl_process_env(SlProcess *p, const SlString *name, const SlString *value) {
    char *text = malloc((size_t)(name->len + value->len) + 2);
    if (!text) sl_panic("process", "out of memory");
    memcpy(text, name->bytes, (size_t)name->len);
    text[name->len] = '=';
    memcpy(text + name->len + 1, value->bytes, (size_t)value->len);
    text[name->len + 1 + value->len] = 0;
    add_text(&p->sets, &p->set_count, text);
}

void sl_process_dir(SlProcess *p, const SlString *path) { p->dir = c_text(path); }

static void close_fd(int *fd) {
    if (*fd < 0) return;
    sl_fd_forget(*fd);
    close(*fd);
    *fd = -1;
}

static void reap(void *pid) {
    while (waitpid((pid_t)(intptr_t)pid, NULL, 0) < 0 && errno == EINTR) {}
}

void sl_process_free(SlProcess *p) {
    close_fd(&p->in);
    close_fd(&p->out[0].fd);
    close_fd(&p->out[1].fd);
    close_fd(&p->pidfd);
    if (p->pid > 0) {
        kill(p->pid, SIGKILL);
        sl_blocking_detached(reap, (void *)(intptr_t)p->pid);
    }
    if (p->free_more) p->free_more(p);
    for (int i = 0; i < p->argc; i++) free(p->argv[i]);
    for (int i = 0; i < p->set_count; i++) free(p->sets[i]);
    free(p->argv);
    free(p->sets);
    free(p->dir);
    free(p->out[0].bytes);
    free(p->out[1].bytes);
    sl_release(p->failure);
    free(p);
}

/* The environment it starts with: this program's, with each of `sets` replacing the variable of the same name. */
static char **merged_environment(SlProcess *p) {
    char **all = NULL;
    int count = 0;
    add_text(&all, &count, NULL);
    count = 0;
    for (char **from = environ; from && *from; from++) {
        const size_t name = strcspn(*from, "=");
        bool replaced = false;
        for (int i = 0; i < p->set_count && !replaced; i++) {
            replaced = strncmp(p->sets[i], *from, name + 1) == 0 && (*from)[name] == '=';
        }
        if (!replaced) add_text(&all, &count, *from);
    }
    for (int i = 0; i < p->set_count; i++) add_text(&all, &count, p->sets[i]);
    return all;
}

typedef struct Report {
    int stage, code;
} Report;

static void say_and_leave(int report, int stage) {
    const Report what = {stage, errno};
    (void)!write(report, &what, sizeof what);
    _exit(127);
}

/*
 * Runs in the child, where only async-signal-safe calls are allowed. Each of `given` becomes that descriptor, or is -1 to keep this program's.
 *
 * On Linux the child is made by vfork, so it shares this program's memory until it execs. That's why starting one costs the same however big the heap is, and why nothing here can change
 * anything the parent will look at: `given` is copied, and any handler this program installed is reset to the default before anything could run it in the child. The parent's signals are blocked until then.
 */
static void become(SlProcess *p, const int given_by_parent[3], int report, pid_t parent, char **env, bool same_path) {
    int given[3] = {given_by_parent[0], given_by_parent[1], given_by_parent[2]};
#ifdef __linux__
    prctl(PR_SET_PDEATHSIG, SIGTERM); /* if the program dies in any way, this doesn't outlive it. macOS has nothing like it */
#endif
    if (getppid() != parent) _exit(127); /* it already had */
    for (int sig = 1; sig < NSIG; sig++) {
        struct sigaction now;
        if (sigaction(sig, NULL, &now) == 0 && now.sa_handler != SIG_DFL && now.sa_handler != SIG_IGN) signal(sig, SIG_DFL);
    }
    signal(SIGPIPE, SIG_DFL);
    signal(SIGCHLD, SIG_DFL);
    sigset_t none;
    sigemptyset(&none);
    sigprocmask(SIG_SETMASK, &none, NULL);
    /* A program started with stdin closed gets a pipe as descriptor 0, so nothing below is safe until they're all clear of the first three. */
    report = fcntl(report, F_DUPFD_CLOEXEC, 3);
    for (int i = 0; i < 3; i++) {
        if (given[i] >= 0 && given[i] < 3) given[i] = fcntl(given[i], F_DUPFD_CLOEXEC, 3);
    }
    for (int i = 0; i < 3; i++) {
        if (given[i] >= 0) dup2(given[i], i);
    }
    if (p->in_child) p->in_child();
#ifdef __linux__
    syscall(SYS_close_range, 3, ~0U, 4 /* CLOSE_RANGE_CLOEXEC, and musl has no wrapper for it */);
#else
    const int limit = getdtablesize();
    for (int fd = 3; fd < limit && fd < (1 << 16); fd++) fcntl(fd, F_SETFD, FD_CLOEXEC);
#endif
    if (p->dir && chdir(p->dir) < 0) say_and_leave(report, STAGE_DIRECTORY);
#ifdef __linux__
    if (!same_path) environ = env; /* only when this was forked, as otherwise this memory is the parent's */
    execvpe(p->argv[0], p->argv, env);
#else
    (void)same_path;
    environ = env;
    execvp(p->argv[0], p->argv);
#endif
    say_and_leave(report, STAGE_EXEC);
}

/*
 * A child started with a group of its own has a guard in that group, which stops the group when this program has gone, however it went, SIGKILL included.
 * It waits on a pipe that only this program can write to, and nothing ever does: the pipe ends when this program does. It's made the first time it's
 * needed, so a program that never asks for a group has no pipe and no guard.
 */
static int pipe_closed_on_exec(int fds[2]);
static int program_alive[2] = {-1, -1};
static pthread_once_t alive_once = PTHREAD_ONCE_INIT;
static void make_program_alive(void) { pipe_closed_on_exec(program_alive); }

enum { GUARD_GRACE_MS = 1000 };

/* A fork, so only what's safe after a fork in a program with threads is called. It keeps nothing open but its end of the pipe, or it would hold up whoever
 * reads this program's output, or a child's input. Signals are blocked, so a SIGTERM to the group doesn't stop it, and only SIGKILL does, the last step. */
static pid_t start_guard(pid_t group) {
    pthread_once(&alive_once, make_program_alive);
    if (program_alive[0] < 0) return -1;
    sigset_t all, was;
    sigfillset(&all);
    pthread_sigmask(SIG_SETMASK, &all, &was);
    const pid_t guard = fork();
    if (guard != 0) {
        pthread_sigmask(SIG_SETMASK, &was, NULL);
        return guard;
    }
    setpgid(0, group);
    if (getpgrp() != group) _exit(0); /* from outside the group it could signal someone else's */
    dup2(program_alive[0], 0);
    close(1);
    close(2);
#ifdef __linux__
    syscall(SYS_close_range, 3, ~0U, 0);
#else
    const int limit = getdtablesize();
    for (int fd = 3; fd < limit && fd < (1 << 16); fd++) close(fd);
#endif
    char nothing;
    while (read(0, &nothing, 1) < 0 && errno == EINTR) {}
    kill(-group, SIGTERM);
    const struct timespec grace = {.tv_sec = GUARD_GRACE_MS / 1000, .tv_nsec = GUARD_GRACE_MS % 1000 * 1000000L};
    nanosleep(&grace, NULL);
    kill(-group, SIGKILL);
    _exit(0);
}

/* Whether the child's PATH is this program's. Only then can it start by vfork, from shared memory, where execvpe searches this program's PATH. */
static bool has_our_path(char **env) {
    const char *ours = getenv("PATH");
    for (char **at = env; *at; at++) {
        if (strncmp(*at, "PATH=", 5) == 0) return ours && strcmp(*at + 5, ours) == 0;
    }
    return !ours;
}

static int pipe_closed_on_exec(int fds[2]) {
    if (pipe(fds) < 0) return -1;
    fcntl(fds[0], F_SETFD, FD_CLOEXEC);
    fcntl(fds[1], F_SETFD, FD_CLOEXEC);
    return 0;
}

static int open_ours(int fd) {
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
    sl_fd_register(fd);
    return fd;
}

static void fail(SlProcess *p, const char *what, const char *name, int code) {
    char text[1024];
    snprintf(text, sizeof text, "%s `%s`: %s", what, name, strerror(code));
    p->failure = sl_string_copy_valid(text, (int64_t)strlen(text));
}

void sl_process_start(SlProcess *p, int64_t in, int64_t out, int64_t err) {
    if (sl_test_reads) sl_test_reads(NULL, 0);
    /* Writing to a child that's gone must fail in `write`, not end this program. A program that never gives a child its input keeps the signal. */
    if (in == PIPED) signal(SIGPIPE, SIG_IGN);
    const int64_t modes[3] = {in, out, err};
    int given[3] = {-1, -1, -1}, ours[3] = {-1, -1, -1}, report[2] = {-1, -1};
    bool failed = pipe_closed_on_exec(report) < 0;
    for (int i = 0; i < 3 && !failed; i++) {
        if (modes[i] == MERGED) {
            given[i] = fcntl(given[1], F_DUPFD_CLOEXEC, 0); /* stdout's end, which comes first */
            failed = given[i] < 0;
        } else if (modes[i] == NOTHING) {
            given[i] = open("/dev/null", (i == 0 ? O_RDONLY : O_WRONLY) | O_CLOEXEC);
            failed = given[i] < 0;
        } else if (modes[i] == PIPED) {
            int ends[2];
            failed = pipe_closed_on_exec(ends) < 0;
            if (!failed) {
                given[i] = ends[i == 0 ? 0 : 1];
                ours[i] = ends[i == 0 ? 1 : 0];
            }
        }
    }
    const int why = errno;
    char **env = failed ? NULL : merged_environment(p);
    const pid_t parent = getpid();
#ifdef __linux__
    const bool same_path = !failed && has_our_path(env);
    sigset_t all, was;
    sigfillset(&all);
    pthread_sigmask(SIG_SETMASK, &all, &was);
    const pid_t pid = failed ? -1 : same_path ? vfork() : fork();
    if (pid == 0) become(p, given, report[1], parent, env, same_path);
    const int forked = errno;
    pthread_sigmask(SIG_SETMASK, &was, NULL);
#else
    const pid_t pid = failed ? -1 : fork();
    if (pid == 0) become(p, given, report[1], parent, env, false);
    const int forked = errno;
#endif
    free(env);
    for (int i = 0; i < 3; i++) {
        if (given[i] >= 0) close(given[i]);
    }
    if (report[1] >= 0) close(report[1]);
    Report said;
    ssize_t got = 0;
    if (pid > 0) {
        while ((got = read(report[0], &said, sizeof said)) < 0 && errno == EINTR) {}
    }
    if (report[0] >= 0) close(report[0]);
    if (pid <= 0 || got == (ssize_t)sizeof said) {
        if (pid > 0) {
            while (waitpid(pid, NULL, 0) < 0 && errno == EINTR) {}
            if (said.stage == STAGE_DIRECTORY) fail(p, "can't start in", p->dir, said.code);
            else fail(p, "can't run", p->argv[0], said.code);
        } else {
            fail(p, "can't start", p->argv[0], failed ? why : forked);
        }
        for (int i = 0; i < 3; i++) {
            if (ours[i] >= 0) close(ours[i]);
        }
        return;
    }
    p->pid = p->to = pid;
    if (ours[0] >= 0) p->in = open_ours(ours[0]);
    if (ours[1] >= 0) p->out[0].fd = open_ours(ours[1]);
    if (ours[2] >= 0) p->out[1].fd = open_ours(ours[2]);
#ifdef __linux__
    const int pidfd = (int)syscall(SYS_pidfd_open, pid, 0);
    if (pidfd >= 0) {
        fcntl(pidfd, F_SETFD, FD_CLOEXEC);
        p->pidfd = open_ours(pidfd);
    }
#endif
}

SlString *sl_process_failure(SlProcess *p) {
    if (p->failure) sl_retain(p->failure);
    return p->failure;
}

/* Reads once more into `s`, parking until there's something, and says whether it got anything. */
static bool fill(Incoming *s) {
    if (s->fd < 0) return false;
    if (s->capacity - s->to < READ_SIZE) {
        if (s->from > 0) {
            memmove(s->bytes, s->bytes + s->from, s->to - s->from);
            s->to -= s->from;
            s->from = 0;
        }
        if (s->capacity - s->to < READ_SIZE) {
            s->capacity = s->capacity ? s->capacity * 2 : READ_SIZE * 2;
            s->bytes = realloc(s->bytes, s->capacity);
            if (!s->bytes) sl_panic("process", "out of memory");
        }
    }
    for (;;) {
        const ssize_t got = read(s->fd, s->bytes + s->to, s->capacity - s->to);
        if (got > 0) {
            s->to += (size_t)got;
            return true;
        }
        if (got < 0 && errno == EINTR) continue;
        if (got < 0 && errno == EAGAIN) {
            if (sl_fd_wait(s->fd, false, 0) != SL_FD_READY) return false;
            continue;
        }
        close_fd(&s->fd);
        return false;
    }
}

int64_t sl_process_handle(SlProcess *p) { return (int64_t)(intptr_t)p; }

/* Past `max` the child is killed, as nothing's going to use what it writes, and that ends whatever's reading its other output or writing its input. */
bool sl_process_drain(int64_t handle, int64_t stream, int64_t max) {
    SlProcess *p = (SlProcess *)(intptr_t)handle;
    Incoming *s = &p->out[stream];
    while (fill(s)) {
        if ((int64_t)(s->to - s->from) <= max) continue;
        sl_process_signal(p, true);
        close_fd(&s->fd);
        return false;
    }
    return true;
}

void sl_process_feed(int64_t handle, const SlString *data) {
    SlProcess *p = (SlProcess *)(intptr_t)handle;
    sl_process_write(p, data);
    sl_process_close_input(p);
}

SlString *sl_process_drained(SlProcess *p, int64_t stream) {
    Incoming *s = &p->out[stream];
    return sl_string_copy_valid(s->bytes ? s->bytes + s->from : "", (int64_t)(s->to - s->from));
}

SlString *sl_process_read_line(SlProcess *p, int64_t stream) {
    Incoming *s = &p->out[stream];
    size_t searched = s->from;
    for (;;) {
        const char *end = s->to > searched ? memchr(s->bytes + searched, '\n', s->to - searched) : NULL;
        if (end) {
            const size_t length = (size_t)(end - (s->bytes + s->from));
            SlString *line = sl_string_copy_valid(s->bytes + s->from, (int64_t)length);
            s->from += length + 1;
            return line;
        }
        const size_t kept = s->to - s->from; /* `fill` can move what's unread to the start */
        if (!fill(s)) break;
        searched = s->from + kept;
    }
    if (s->to == s->from) return NULL;
    SlString *last = sl_string_copy_valid(s->bytes + s->from, (int64_t)(s->to - s->from));
    s->from = s->to;
    return last;
}

static SlString *take_all(Incoming *s) {
    SlString *some = sl_string_copy(s->bytes + s->from, (int64_t)(s->to - s->from));
    s->from = s->to;
    return some;
}

SlString *sl_process_read(SlProcess *p, int64_t stream) {
    Incoming *s = &p->out[stream];
    if (s->to == s->from && !fill(s)) return NULL;
    return take_all(s);
}

static void free_extras(SlProcess *p);

/* Something to wait on that's ready when either output has something, as the reactor waits on one descriptor at a time: an epoll or a kqueue of the two. */
static int either_of(SlProcess *p) {
    if (p->either >= 0) return p->either;
#ifdef __linux__
    const int either = epoll_create1(EPOLL_CLOEXEC);
    if (either < 0) return -1;
    for (int i = 0; i < 2; i++) {
        struct epoll_event e = {.events = EPOLLIN, .data.u32 = (uint32_t)i};
        epoll_ctl(either, EPOLL_CTL_ADD, p->out[i].fd, &e);
    }
#else
    const int either = kqueue();
    if (either < 0) return -1;
    fcntl(either, F_SETFD, FD_CLOEXEC);
    struct kevent e[2];
    for (int i = 0; i < 2; i++) EV_SET(&e[i], p->out[i].fd, EVFILT_READ, EV_ADD, 0, 0, NULL);
    kevent(either, e, 2, NULL, 0, NULL);
#endif
    p->either = open_ours(either);
    p->free_more = free_extras;
    return p->either;
}

/* Whether a descriptor has something to read, or has ended, now. */
static bool readable(int fd) {
    struct pollfd one = {.fd = fd, .events = POLLIN};
    return poll(&one, 1, 0) > 0;
}

SlString *sl_process_read_either(SlProcess *p) {
    for (;;) {
        const int first = p->last == 1 ? 1 : 0; /* stdout, unless it was read last, so a busy one can't keep the other waiting */
        for (int k = 0; k < 2; k++) {
            const int i = (first + k) % 2;
            if (p->out[i].to > p->out[i].from) {
                p->last = i + 1;
                return take_all(&p->out[i]);
            }
        }
        Incoming *out = &p->out[0], *err = &p->out[1];
        if (out->fd < 0 && err->fd < 0) return NULL;
        if (out->fd < 0 || err->fd < 0) {
            Incoming *only = out->fd < 0 ? err : out;
            if (!fill(only) && only->fd >= 0) return NULL; /* cancelled, as the end closes it */
            continue;
        }
        bool any = false;
        for (int i = 0; i < 2; i++) {
            if (readable(p->out[i].fd)) {
                (void)fill(&p->out[i]);
                any = true;
            }
        }
        if (any) continue;
        const int either = either_of(p);
        if (either < 0) {
            if (!fill(out) && out->fd >= 0) return NULL; /* with nothing to wait on both, stdout alone */
            continue;
        }
        if (sl_fd_wait(either, false, 0) != SL_FD_READY) return NULL;
#ifdef __linux__
        struct epoll_event seen[2]; /* only to empty its list, so the next thing to arrive is news to the reactor's own */
        (void)epoll_wait(either, seen, 2, 0);
#else
        struct kevent seen[2];
        const struct timespec now = {0, 0};
        (void)kevent(either, NULL, 0, seen, 2, &now);
#endif
    }
}

int64_t sl_process_read_from(SlProcess *p) { return p->last - 1; }

int64_t sl_process_pid(SlProcess *p) { return p->to < 0 ? -p->to : p->to; }

/* `group: true` is calls of its own, so a program that never asks for a group has none of this in it. */
static void lead_a_group(void) { setpgid(0, 0); } /* in the child, before it runs anything, and `start` returns only once it has */

void sl_process_want_group(SlProcess *p) { p->in_child = lead_a_group; }

static void free_extras(SlProcess *p) {
    close_fd(&p->either);
    if (p->guard <= 0) return;
    kill(p->to, SIGKILL); /* what it left in its group, and the guard, which keeps the group's number from being reused until now */
    sl_blocking_detached(reap, (void *)(intptr_t)p->guard);
}

void sl_process_guard(SlProcess *p) {
    if (p->pid <= 0 || getpgid(p->pid) != p->pid) return;
    p->guard = start_guard(p->pid);
    if (p->guard <= 0) return;
    p->to = -p->pid;
    p->free_more = free_extras;
}

bool sl_process_write(SlProcess *p, const SlString *data) {
    int64_t done = 0;
    while (done < data->len) {
        if (p->in < 0) return false;
        const ssize_t wrote = write(p->in, data->bytes + done, (size_t)(data->len - done));
        if (wrote > 0) {
            done += wrote;
        } else if (wrote < 0 && errno == EAGAIN) {
            if (sl_fd_wait(p->in, true, 0) != SL_FD_READY) return false;
        } else if (!(wrote < 0 && errno == EINTR)) {
            return false;
        }
    }
    return true;
}

void sl_process_close_input(SlProcess *p) { close_fd(&p->in); }

static bool collect(SlProcess *p, int flags) {
    int status;
    pid_t got;
    while ((got = waitpid(p->pid, &status, flags)) < 0 && errno == EINTR) {}
    if (got == 0) return false;
    p->code = got < 0 ? -1 : WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
    p->pid = 0;
    return true;
}

int64_t sl_process_wait(SlProcess *p) {
    while (p->pid > 0 && !collect(p, WNOHANG)) {
        if (p->pidfd >= 0) {
            if (sl_fd_wait(p->pidfd, false, 0) != SL_FD_READY) return -1;
        } else { /* macOS, or a kernel without pidfd. On the pool, a cancelled task couldn't leave until the child did */
            sl_sleep_ms(5);
            if (sl_unwinding) return -1;
        }
    }
    close_fd(&p->pidfd);
    return p->code;
}

/* With a group and a guard, the group is signalled, which is there for as long as the guard is, after the child itself has gone too. Without the guard, a
 * group whose child is gone may be someone else's by now. */
static void send_signal(SlProcess *p, int sig) {
    if (p->to < 0 || p->pid > 0) kill(p->to, sig);
}

void sl_process_signal(SlProcess *p, bool hard) { send_signal(p, hard ? SIGKILL : SIGTERM); }

void sl_process_lend_terminal(bool lend) {
    if (sl_terminal_lend) sl_terminal_lend(lend);
}

/* By its number in process.slop's `Signal.code`. */
static int signal_number(int64_t code) {
    static const int NUMBERS[] = {SIGHUP, SIGINT, SIGTERM, SIGKILL, SIGUSR1, SIGUSR2, SIGSTOP, SIGCONT};
    return code >= 0 && code < (int64_t)(sizeof NUMBERS / sizeof NUMBERS[0]) ? NUMBERS[code] : 0;
}

void sl_process_send(SlProcess *p, int64_t code) {
    const int sig = signal_number(code);
    if (sig) send_signal(p, sig);
}

int64_t sl_process_kill(int64_t pid, int64_t code) {
    if (pid <= 0) return EINVAL; /* process.slop refuses these first: they'd be a group, or every process */
    if (pid > INT32_MAX) return ESRCH;
    return kill((pid_t)pid, signal_number(code)) == 0 ? 0 : errno;
}

/* `onSignal`. Each handler has a slot, with a pipe the C handler writes a byte to, which wakes its task through the reactor. The task does the rest, as Sloppy
 * code can't run in a signal handler. Several that arrive before the task reads come to one wake. */
enum { LISTENERS = 64 };
typedef struct {
    _Atomic int sig; /* 0 while the slot is free, or being taken or given back */
    int read, write;
    bool used, registered; /* taken, and its pipe is known to the reactor of the thread its task waits on */
} Listener;
static Listener listeners[LISTENERS];
static _Atomic int handling; /* C handlers running now, which a slot that changes waits out, so none writes to a pipe that's closed */
static pthread_mutex_t listeners_lock = PTHREAD_MUTEX_INITIALIZER;
static uint8_t installed, ignored; /* bits by signal: the C handler is on it, and it was ignored before that */

static int bit_of(int sig) { return sig == SIGHUP ? 1 : sig == SIGUSR1 ? 2 : 4; }

static void on_listened_signal(int sig) {
    const int saved = errno;
    atomic_fetch_add(&handling, 1);
    bool heard = false;
    for (int i = 0; i < LISTENERS; i++) {
        if (atomic_load(&listeners[i].sig) != sig) continue;
        const char one = 1;
        (void)!write(listeners[i].write, &one, 1); /* a full pipe is already a wake */
        heard = true;
    }
    atomic_fetch_sub(&handling, 1);
    /* Nobody listens any more, as after a test whose handler it was: what it would do with no handler, which is to end the program, unless it was ignored. */
    if (!heard && !(ignored & bit_of(sig))) {
        struct sigaction plain = {.sa_handler = SIG_DFL};
        sigemptyset(&plain.sa_mask);
        sigaction(sig, &plain, NULL);
        raise(sig);
    }
    errno = saved;
}

static void wait_out_handlers(void) {
    while (atomic_load(&handling) > 0) sched_yield();
}

/* A slot for a handler of `code`, from now on, so a signal that comes as soon as `onSignal` returns is heard. -1 if they're all taken. */
int64_t sl_process_listen(int64_t code) {
    const int sig = signal_number(code);
    int fds[2];
    if (pipe_closed_on_exec(fds) < 0) return -1;
    fcntl(fds[0], F_SETFL, O_NONBLOCK);
    fcntl(fds[1], F_SETFL, O_NONBLOCK);
    pthread_mutex_lock(&listeners_lock);
    int slot = -1;
    for (int i = 0; i < LISTENERS && slot < 0; i++) {
        if (!listeners[i].used) slot = i;
    }
    if (slot >= 0) {
        Listener *l = &listeners[slot];
        l->used = true;
        l->registered = false;
        l->read = fds[0];
        l->write = fds[1];
        atomic_store(&l->sig, sig);
        if (!(installed & bit_of(sig))) {
            installed |= (uint8_t)bit_of(sig);
            /* `import std/term` has it while the terminal's changed, and puts the terminal back before passing it on here. */
            struct sigaction action = {.sa_handler = on_listened_signal, .sa_flags = SA_RESTART}, before;
            sigemptyset(&action.sa_mask);
            if (sigaction(sig, NULL, &before) == 0 && before.sa_handler == SIG_IGN) ignored |= (uint8_t)bit_of(sig);
            if (!sl_signal_passer || !sl_signal_passer(sig, on_listened_signal, true)) sigaction(sig, &action, NULL);
        }
    }
    pthread_mutex_unlock(&listeners_lock);
    if (slot < 0) {
        close(fds[0]);
        close(fds[1]);
    }
    return slot;
}

/* Parks until the slot's signal has come since the last time this returned, and says so, or until the task is cancelled, and says not. */
bool sl_process_signal_wait(int64_t slot) {
    Listener *l = &listeners[slot];
    if (!l->registered) {
        sl_fd_register(l->read);
        l->registered = true;
    }
    for (;;) {
        char drained[64];
        const ssize_t got = read(l->read, drained, sizeof drained);
        if (got > 0) {
            while (read(l->read, drained, sizeof drained) > 0) {}
            return true;
        }
        if (got < 0 && errno == EINTR) continue;
        if (got < 0 && errno == EAGAIN) {
            if (sl_fd_wait(l->read, false, 0) != SL_FD_READY) return false;
            continue;
        }
        return false;
    }
}

void sl_process_unlisten(int64_t slot) {
    Listener *l = &listeners[slot];
    pthread_mutex_lock(&listeners_lock);
    atomic_store(&l->sig, 0);
    wait_out_handlers();
    if (l->registered) sl_fd_forget(l->read);
    close(l->read);
    close(l->write);
    l->used = l->registered = false;
    pthread_mutex_unlock(&listeners_lock);
}
