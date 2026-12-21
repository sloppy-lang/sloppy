/*
 * Tasks: stackful coroutines on one scheduler thread, structured by scopes, with channels, a reactor on epoll or kqueue,
 * and a pool for blocking calls. A program that doesn't use tasks links none of this.
 */
#ifndef SLOPPY_TASKS_H
#define SLOPPY_TASKS_H

#include "sloppy.h"

/* Checked by generated code after anything that can fail or park: whether the current task is on its way out. */
enum { SL_UNWIND_NONE, SL_UNWIND_CANCEL, SL_UNWIND_PANIC };
extern _Thread_local uint8_t sl_unwinding;

/* The same question, for a debug build's generated C. clang's fast instruction selector can't read a thread-local, so an inline check falls back to the
 * slow selector, which cost a tenth of compiling that C. Here it's a call, which the fast selector can do, to code compiled at -O2. */
bool sl_unwound(void);

/* A panic starts unwinding the current task instead of exiting, so these return. Generated code checks right after. */
void sl_panic_soft(const char *where, const char *why);
void sl_panic_string_soft(const char *where, SlString *why);
/* The same, without saying so: a failed `assert` or a `snapshot` that differs in a test program has said what failed already. */
void sl_panic_quiet(const char *where, const char *why);
/* The message of the panic being unwound, and stops the unwinding. */
SlString *sl_take_panic(void);
/* Cleanup runs with unwinding paused and cancellation held off, since it mustn't be cut short itself. */
typedef struct SlDefer {
    uint8_t unwinding;
    SlString *panic;
} SlDefer;
SlDefer sl_defer_begin(void);
void sl_defer_end(SlDefer saved);

typedef struct SlTask SlTask;
SlTask *sl_current_task(void);
/* The HTTP connection a task is answering. http.c sets it when the task opens one and clears it when it closes, so a handler's calls find it without searching. */
void *sl_task_answering(SlTask *t);
void sl_task_set_answering(SlTask *t, void *conn);
bool sl_task_held(void); /* it's inside `sl_hold_still`, where giving way is a panic */

typedef struct SlScope {
    SlObj h;
    SlTask *owner, *first;
    int64_t active;
    bool cancelled, ended, interrupted_owner;
    bool left; /* its body has been left, so nothing more can be given to `onEnd` */
    SlString *panic; /* the first panic among its tasks */
    struct Remote *remotes; /* those of its tasks that are on other cores */
    struct SlOnEnd *on_end; /* what `onEnd` was given, last first. Made by the first */
} SlScope;

/* Calls a closure the program made, with its arguments after it. A program compiled from its IR for wasm32 (`sloppy emit-ll`) makes its
 * functions take and give 8-byte words, where C's take an address and give SlUnit, and wasm checks that a call and what it calls
 * agree: the scheduler it links is built with SL_CLOSURE_WORDS (site/objects.sh's tasks_ir.o). Elsewhere the two are the same. */
#if defined(__wasm__) && defined(SL_CLOSURE_WORDS)
#define SL_CLOSURE_RUN(f) ((uint64_t(*)(uint64_t))(f)->fn)((uint64_t)(uintptr_t)(f))
#define SL_CLOSURE_RUN_RANGE(f, from, to) ((uint64_t(*)(uint64_t, int64_t, int64_t))(f)->fn)((uint64_t)(uintptr_t)(f), from, to)
#else
#define SL_CLOSURE_RUN(f) ((SlUnit(*)(SlClosure *))(f)->fn)(f)
#define SL_CLOSURE_RUN_RANGE(f, from, to) ((SlUnit(*)(SlClosure *, int64_t, int64_t))(f)->fn)(f, from, to)
#endif

SlScope *sl_scope_new(void);
void sl_scope_spawn(SlScope *s, SlClosure *task); /* takes the closure, and lends the scope */
void sl_scope_on_end(SlScope *s, SlClosure *f); /* takes the closure, and lends the scope */
/* Runs what `onEnd` was given, last first, then waits for its tasks, first cancelling them if `early` or if one of those panicked. A task's panic comes out here.
 * Safe to call twice. */
void sl_scope_end(SlScope *s, bool early);
/* `sl_scope_end` for the scope a fixture provides from, which has to end so its test can. If its tasks haven't ended `ns` after its body was left, says so,
 * naming the fixture, and cancels them. Says which of these it was: */
enum { SL_SCOPE_ENDED, SL_SCOPE_LATE, SL_SCOPE_TASK_PANICKED /* at any time, while the test had what it provided or as it ended */ };
int sl_scope_end_within(SlScope *s, bool early, int64_t ns, const char *fixture);
/* Whether a panic among the tasks of a scope this task owns is due to come out at that scope's end. */
bool sl_task_interrupted(void);
void sl_scope_cancel(SlScope *s); /* its tasks, and its owner carries on */

typedef struct SlChan {
    SlObj h;
    char *items;
    int64_t capacity, count, head, item_size;
    bool closed;
    /* How many of `count` belong to receivers that have been woken for them and haven't run yet. Whoever comes along meanwhile doesn't see those, or a
       busy channel would feed its newcomers and leave whoever waited longest at the back each time. */
    int64_t promised;
    SlTask *senders, *senders_tail, *receivers, *receivers_tail;
} SlChan;

SlChan *sl_chan_new(int64_t capacity, int64_t item_size, void (*drop)(SlObj *));
/* `send` is false if the channel is closed or the task is cancelled, and then the item is still the caller's. */
bool sl_chan_send(SlChan *c, const void *item);
/* False once it's closed and empty, or if the task is cancelled. */
bool sl_chan_recv(SlChan *c, void *item);
/* The same, waiting at most `ns`. Also false if the time ran out, which `sl_chan_is_closed` tells apart. */
bool sl_chan_recv_within(SlChan *c, void *item, int64_t ns);
/* `send` without waiting: false if it's full, closed or the task is cancelled, and then the item is still the caller's. */
bool sl_chan_try_send(SlChan *c, const void *item);
bool sl_chan_is_closed(SlChan *c);
void sl_chan_close(SlChan *c);
/* For a channel's drop function: takes out what's left, without parking, and frees the buffer when it's empty. */
bool sl_chan_pop(SlChan *c, void *item);

void sl_sleep_ns(int64_t ns);
static inline void sl_sleep_ms(int64_t ms) { sl_sleep_ns(ms <= 0 ? 0 : ms > INT64_MAX / 1000000 ? INT64_MAX : ms * 1000000); }
void sl_yield(void);

/* The first of these to be called takes SIGTERM and SIGINT, unless something already has them, and a second signal ends the program as usual. */
bool sl_program_stopping(void);
int64_t sl_program_stop_signal(void); /* the first signal that asked it to stop, or 0 */
bool sl_program_wait_for_stop(int64_t ns); /* waits until it's asked to stop or `ns` pass, and says whether it was asked. A negative `ns` waits with no limit */
void sl_program_stop(void);
void sl_program_stop_release(void); /* forgets a `program.stop()`, for the test runner after each test, and leaves a signal as it was */
void sl_program_note_stop(int sig); /* for a signal handler that has the signals for its own reasons, so this hears too, and which one */
void sl_program_take_stop_signals(void); /* SIGTERM and SIGINT stop the program from here on, even if they were ignored, as a server needs */

/* Runs `f`, which is lent. Anything in it that would give way stops there as a panic, instead of letting another task in. */
void sl_hold_still(SlClosure *f);
void sl_panic_held(SlString *why);

/* `Cancel`: work run under one with `sl_cancel_run` stops at its next blocking point once it's cancelled (by `sl_cancel_cancel`, its deadline or a watched
 * descriptor hanging up), and unwinds back to the run, where the unwinding stops. `runs` are the ones going on now, on any task. */
enum { SL_CANCEL_LIVE, SL_CANCEL_CANCELLED, SL_CANCEL_TIMED_OUT };
struct SleepToken;
typedef struct SlCancel {
    SlObj h;
    uint64_t deadline_ns; /* on sl_now_ns's clock, or 0 for none */
    uint8_t state;
    struct SlCancelRun *runs; /* under a lock once it's shared with another core */
} SlCancel;
SlCancel *sl_cancel_new(int64_t ns); /* with a deadline `ns` from now, or none if it's negative */
int64_t sl_cancel_due(SlCancel *c); /* that much time left in nanoseconds, or -1 with no deadline */
void sl_cancel_cancel(SlCancel *c);
uint8_t sl_cancel_state(SlCancel *c);
/* Runs `f`, which is lent. Returns SL_CANCEL_LIVE if it ran to the end or was stopped by something else that carries on unwinding; otherwise why `c` stopped it. */
uint8_t sl_cancel_run(SlCancel *c, SlClosure *f);
/* `c` is cancelled when the other end of `fd` hangs up, or at once if it already has. It's held until it's unwatched or the descriptor is forgotten. */
void sl_fd_watch_gone(int fd, SlCancel *c);
void sl_fd_unwatch_gone(int fd);

/* What `TaskLocal` holds for the current task. A spawned task starts with its parent's, and setting it takes over the reference. */
SlObj *sl_task_locals(void);
int64_t sl_task_shown(int64_t by); /* how deep this task is in marshalling something to be shown, after adding `by` */
void sl_task_set_locals(SlObj *locals);

/* Registers a non-blocking descriptor with the reactor. */
void sl_fd_register(int fd);
void sl_fd_forget(int fd); /* before closing it */
/* For a descriptor that tasks on more than one thread wait on, each on its own thread's reactor, as the halves of a split connection can. With `here`, this thread
 * registered it and now shares it. Without, this thread hasn't seen it, and waits on it from now on. Either way it's no longer this thread's to close after a fork,
 * since no thread can tell whether another has closed it and the number is something else's by then. Whoever closes it calls `sl_fd_forget` where it does. */
void sl_fd_join(int fd, bool here);
/* For whoever shares a descriptor that way and closes it under a task that's waiting: no system says the same thing about a socket that's been shut (TCP calls it
 * writable, a Unix socket doesn't), so the task is woken here and not by the socket. `sl_fd_thread` names this thread, and `sl_fd_epoch` which registering of `fd`
 * this thread has, which no other registering of any number on any thread shares. `sl_fd_wake`, from any thread, has the task parked there on that side of `fd`
 * return from `sl_fd_wait` as if it were ready, if the number is still registered as that epoch there. So a wake that arrives after the descriptor was closed and its
 * number given to something else wakes nobody. One can still find a task parked on the same descriptor for something else, so a caller of `sl_fd_wait` that a
 * `sl_fd_wake` can reach looks again at what it was waiting for. Threads don't end, so a name stays good, except across a fork, which `sl_forks` counts. */
void *sl_fd_thread(void);
uint64_t sl_fd_epoch(int fd);
void sl_fd_wake(void *thread, int fd, bool write, uint64_t epoch);
extern int sl_forks;
typedef enum SlFdWait { SL_FD_READY, SL_FD_TIMEOUT, SL_FD_CANCELLED } SlFdWait;
/* Parks until the descriptor may be ready, which it may not be: READY means look again. `deadline_ns` is on sl_now_ns's clock, and 0 means none. */
SlFdWait sl_fd_wait(int fd, bool write, uint64_t deadline_ns);
/* For a connect that said EINPROGRESS: parks until it's connected, or has failed with `*failed` saying why, or until the deadline. A wake while it's still
 * connecting, which `SO_ERROR` doesn't tell from a connection, waits again. */
SlFdWait sl_fd_wait_connect(int fd, uint64_t deadline_ns, int *failed);
int64_t sl_stdin_read(char *into, size_t room); /* `read` of stdin that parks only this task, or -2 if it was stopped first */
int sl_stdin_wait(int64_t ns); /* `sl_stdin_wait_hook`'s, in sloppy.h */
uint64_t sl_now_ns(void);
uint64_t sl_deadline_ns(int64_t ns); /* that long from now, on sl_now_ns's clock */
static inline uint64_t sl_deadline_ms(int64_t ms) { return sl_deadline_ns(ms <= 0 ? 0 : ms > INT64_MAX / 1000000 ? INT64_MAX : ms * 1000000); }
size_t sl_task_stack_size(void); /* how much address space a task takes */
int64_t sl_timers_pending(void); /* for tests */

/* What the libraries call on a stream socket instead of the system calls, so one place knows what a socket is. In every program but one, each is just the
 * system call it's named for, as the defines below say, so the libraries compile to the code they'd be without this. None of them waits: a caller told to
 * try again parks in `sl_fd_wait`, as it always has. Datagrams, and a descriptor handed over by another process, still go to the system. */
int sl_io_error(int fd); /* what became of a connect that had to wait: 0, or why not */
int64_t sl_io_unsent(int fd); /* how much written to the socket the other end hasn't taken yet, or -1 where the system can't say */
#ifndef SL_SIM
#define sl_io_socket(family, type) socket((family), (type), 0)
#define sl_io_bind bind
#define sl_io_listen listen
#define sl_io_connect connect
#define sl_io_accept(fd) accept((fd), NULL, NULL)
#define sl_io_accept_ready(fd) accept4((fd), NULL, NULL, SOCK_NONBLOCK | SOCK_CLOEXEC) /* and it's non-blocking and closes on exec already */
#define sl_io_getsockname getsockname
#define sl_io_getpeername getpeername
#define sl_io_read read
#define sl_io_peek(fd, into, room) recv((fd), (into), (room), MSG_PEEK | MSG_DONTWAIT) /* without taking it, or waiting */
#define sl_io_write(fd, from, len) send((fd), (from), (len), MSG_NOSIGNAL) /* never raises SIGPIPE, here and below. Where the system has no MSG_NOSIGNAL, each file that uses these defines it */
#define sl_io_sendmsg(fd, message) sendmsg((fd), (message), MSG_NOSIGNAL)
#define sl_io_write_more(fd, from, len) send((fd), (from), (len), MSG_NOSIGNAL | MSG_MORE) /* with more to follow at once, so a head can share a packet with it */
#ifdef __linux__
/* Bytes of a file to a stream socket, which the kernel moves without them passing through the program. It raises SIGPIPE, as it takes no MSG_NOSIGNAL, so the
 * libraries go through `sl_send_file`, which keeps that away, and never call this themselves. */
#define sl_io_sendfile(fd, file, at, len) sendfile((fd), (file), (at), (len))
#endif
#define sl_io_shutdown shutdown
#define sl_io_close close
#else
/* The one that differs: a test program with a `sim test` in it, where a test can stand in for the network, as the end of tasks.c says. The types are
 * spelled out so generated code, which includes this, doesn't read the system's socket headers: `uint32_t` is `socklen_t`. */
struct sockaddr;
struct msghdr;
int sl_io_socket(int family, int type);
int sl_io_bind(int fd, const struct sockaddr *at, uint32_t len);
int sl_io_listen(int fd, int backlog);
int sl_io_connect(int fd, const struct sockaddr *to, uint32_t len);
int sl_io_accept(int fd);
#ifndef __APPLE__
int sl_io_accept_ready(int fd);
#endif
int sl_io_getsockname(int fd, struct sockaddr *into, uint32_t *len);
int sl_io_getpeername(int fd, struct sockaddr *into, uint32_t *len);
int64_t sl_io_read(int fd, void *into, size_t room);
int64_t sl_io_peek(int fd, void *into, size_t room);
int64_t sl_io_write(int fd, const void *from, size_t len);
int64_t sl_io_sendmsg(int fd, const struct msghdr *message);
int64_t sl_io_write_more(int fd, const void *from, size_t len);
int64_t sl_io_sendfile(int fd, int file, int64_t *at, size_t len); /* read and written here, so a simulated peer gets it in pieces as it gets any write */
int sl_io_shutdown(int fd, int how);
int sl_io_close(int fd);
/* Runs a `sim test` once for each seed until one fails, and says which one. It's 100 seeds from 1, or SLOPPY_SIM_SEEDS of them, or only SLOPPY_SIM_SEED
 * (`sloppy test`'s `--seeds` and `--seed`). `test` is one whole run, including its cleanup. */
bool sl_sim_test(bool (*test)(void));
/* For `import std/random`, which seeds from the test's own generator so that a seed gives the same numbers each time: which run this is, from 1 and different for
 * each seed of each test, or 0 outside one, and the generator's next number. */
uint64_t sl_sim_run(void);
uint64_t sl_sim_draw(void);
#endif

/* At most `len` bytes of the regular file `file`, from `*at`, to the non-blocking stream socket `fd`, without them passing through the program, and `*at` moved
 * on past them. It's `sl_io_sendfile` without the two things a library mustn't do from a task. A file whose pages aren't all in memory would make the call wait
 * for the disk, so then it's made on the blocking pool, as a read of the file would be. And it never raises SIGPIPE.
 *
 * What came back: how many bytes went, which can be fewer than `len` when the socket had room for only that many. 0 if the file ends at `*at`. -1 with `errno`
 * EAGAIN when the socket has no room, for the caller to wait as for a write, and ENOSYS where the system has no such call, or EINVAL where the file system
 * can't, for the caller to read and write instead. Any other error is the connection's. It parks only if it went to the pool, and then a task cancelled
 * meanwhile has `sl_unwinding` set when this returns. */
int64_t sl_send_file(int fd, int file, int64_t *at, size_t len);

/* Runs `fn(arg)` on the blocking pool and parks this task until it's done. A program with tasks makes every `fs` call this way. Like anything on the pool,
 * `fn` mustn't touch Sloppy objects, whose counts aren't atomic. */
void sl_blocking(void (*fn)(void *), void *arg);
/* `sl_blocking`, but run right here when nothing else could be waiting for this thread. With no `fn` it's a question, answered in the `bool` at `arg`: would this
 * go to the pool? If so, the caller may first try for an answer that needs no waiting, and this call has given other tasks their turn if one was due. */
void sl_blocking_fs(void (*fn)(void *), void *arg);
/* How a C function marked `blocking` is called: on the pool, unless nothing else on this thread could be waiting, or this is inside an `Atom`'s `update`.
 * Unlike `sl_blocking`, being cancelled meanwhile doesn't unwind it here, so what C gave back is always there to be released. */
void sl_blocking_extern(void (*fn)(void *), void *arg);

/* Runs `fn(arg)` on the pool with nothing waiting for it, so it arranges its own reporting and cleanup. Like anything on the pool, it mustn't touch Sloppy
 * objects, whose counts aren't atomic. */
void sl_blocking_detached(void (*fn)(void *), void *arg);
/* A blocking job a task can walk away from, for what can take long and can't be interrupted, as getaddrinfo can: `run(arg)` on the pool, parking until it's
 * done. Unlike `sl_blocking`, its `deadline` (0 for none) or a cancel doesn't wait for it: the job carries on, and `drop(arg)` runs when it ends. So `arg` is the
 * caller's again only if this returns SL_FD_READY, and until then the job can't touch anything of a task's, Sloppy's objects included. SL_FD_READY with
 * `*failed` set is that there wasn't the pipe or the memory to start it, and `arg` is still the caller's. A simulated test refuses it, as it waits on a pipe. */
SlFdWait sl_blocking_until(void (*run)(void *), void (*drop)(void *), void *arg, uint64_t deadline, bool *failed);

/* Calls `body` with ranges that together cover every number below `count`, a few at once on other cores, at most `limit` if it's above 0, and returns when all
 * have finished. What it reaches is marked shared on the way. A panic in one stops those not yet started, and comes out here. */
void sl_parallel_for(SlClosure *body, int64_t count, int64_t limit);
/* Starts `body`, which it takes, in `s` on another core. Returns what `sl_parallel_wait` waits on, which stays on this thread, or NULL after starting a panic. */
void *sl_parallel_start(SlScope *s, SlClosure *body, int64_t core); /* `core` is which, as `sl_task_core` numbers them, or -1 for the least busy worker */
/* `s.spawn(task, on: core)`: starts `body`, which it takes, in `s` on `core`, which has to be this one or one that's running, as something has been sent to it or from
 * it. That's `sl_parallel_start` without what starts a core, so a program that never sends anything anywhere doesn't link it. On this core it's `sl_scope_spawn`. */
void sl_spawn_on(SlScope *s, SlClosure *body, int64_t core);
int64_t sl_usable_cpus(void);
void sl_parallel_wait(void *running); /* until it's finished, or this task is stopped */
/* Set by a program that holds a `TaskLocal`: `frames` without each whose value `crosses` says can't go to another core, held for the caller. */
extern SlObj *(*sl_frames_for_core)(SlObj *frames, bool (*crosses)(SlObj *));
void sl_offer_frames_for_core(SlObj *(*frames_for_core)(SlObj *frames, bool (*crosses)(SlObj *)));

/* In a new process after fork, which has to end with `_exit`: all that's left is the task that called it. */
void sl_tasks_after_fork(void);

/* At the end of a program or test: frees what the main task holds, and says whether it's panicking. */
bool sl_tasks_finish(void);

/* What tells a `blocking` C function that asks `sl_cancelled` that its task is cancelled. It's only in tasks.c as it's compiled with SL_BLOCKING_C, for a
 * program that calls one, so the rest have none of it. These go on lines tasks.c has anyway, so its line numbers, which its checks print, stay the same,
 * and so does every other program. In tasks.c they're a field of a task, its store in `interrupt_task`, and the start of `sl_blocking_extern`. */
#ifdef SL_BLOCKING_C
/* One `blocking` C call: what it calls, and what `sl_cancelled` reads while it runs. A cancel sets `stop`, from the task's own thread, and `said` is that C
 * was told. The task reads `said` once the call is back, which the pool's done list orders after the pool thread's write. */
typedef struct SlBlockingCallNow {
    void (*fn)(void *);
    void *arg;
    _Atomic bool stop;
    bool said;
} SlBlockingCallNow;
#define SL_BLOCKING_FIELDS SlBlockingCallNow *blocking_now; /* the call it's parked for on the pool, or NULL */
#define SL_BLOCKING_TOLD(t) \
    if ((t)->blocking_now) atomic_store_explicit(&(t)->blocking_now->stop, true, memory_order_relaxed)
static void sl_blocking_extern_told(void (*fn)(void *), void *arg);
#define SL_BLOCKING_EXTERN(fn, arg) \
    sl_blocking_extern_told(fn, arg); \
    return;
#else
#define SL_BLOCKING_FIELDS
#define SL_BLOCKING_TOLD(t)
#define SL_BLOCKING_EXTERN(fn, arg)
#endif

#endif
