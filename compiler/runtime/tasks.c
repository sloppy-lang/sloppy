/*
 * The scheduler, folded in from the runtime spike (sloppy-dev's spikes/runtime) and changed in three ways:
 *
 * - There's no scheduler stack. A task that parks picks the next one itself and switches straight to it, polling the reactor
 *   on its own stack if nothing can run. So `main` stays an ordinary task on the process's big stack, which is why a program
 *   needs no setup before its first `scope`, and each park costs one switch rather than two.
 * - It waits in epoll_wait, or kevent on macOS, rather than on a condition variable, and the blocking pool wakes it through the same.
 * - Panics and cancellation unwind through generated code: a flag that generated code checks after anything that can fail.
 */
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

/* WebAssembly (WASI) has one thread, no signals, no mmap and no epoll: a task's stack is allocated, a switch goes through Asyncify, and the reactor
 * only sleeps, so nothing can wait on a descriptor. */
#ifdef __wasi__
#define SL_WASM 1
#include <stddef.h>
#include <stdio_ext.h>
#else
#include <signal.h>
#include <sys/mman.h>

#if defined(__APPLE__) && !defined(SL_USE_KQUEUE)
#define SL_USE_KQUEUE
#endif

#ifdef SL_USE_KQUEUE
#include <sys/event.h>
#else
#include <sys/epoll.h>
#include <sys/eventfd.h>
#endif

#ifdef __APPLE__
#include <sys/select.h>
#else
#include <sched.h>
#include <stdio_ext.h>
#include <sys/ioctl.h>
#include <sys/syscall.h>
#include <sys/uio.h>
#endif

#include <netinet/in.h>
#include <stddef.h>
#include <sys/socket.h>
#include <sys/un.h>
#endif

#include "tasks.h"

#ifndef MSG_NOSIGNAL
#define MSG_NOSIGNAL 0 /* macOS doesn't have it: a socket there gets SO_NOSIGPIPE from whoever made it, or SIGPIPE is ignored */
#endif
#ifndef MSG_MORE
#define MSG_MORE 0 /* nor this, and there a head goes in a packet of its own */
#endif
#if defined(__linux__) && !defined(SL_SIM)
#include <sys/sendfile.h>
#endif

#if !(defined(__x86_64__) && defined(__linux__)) && !defined(__aarch64__) && !defined(SL_WASM)
#error "Tasks only have a context switch for x86-64 Linux, and arm64 Linux and macOS, so far."
#endif

#ifndef MAP_STACK
#define MAP_STACK 0 /* macOS has no such flag, and doesn't need one */
#endif

/* SL_ASAN and SL_TSAN are sloppy.h's. */
#ifdef SL_ASAN
void __sanitizer_start_switch_fiber(void **fake_stack_save, const void *bottom, size_t size);
void __sanitizer_finish_switch_fiber(void *fake_stack_save, const void **bottom_old, size_t *size_old);
void __asan_unpoison_memory_region(void const volatile *addr, size_t size);
#endif

#ifdef SL_TSAN
void *__tsan_get_current_fiber(void);
void *__tsan_create_fiber(unsigned flags);
void __tsan_destroy_fiber(void *fiber);
void __tsan_switch_to_fiber(void *fiber, unsigned flags);

/* OpenSSL isn't built for ThreadSanitizer, so TSan can't see its locks and atomics, only the `memcpy` and `memcmp` it calls. Two handshakes on two cores then
 * look like a race inside libcrypto, in about a third of runs of tests/parallel's TLS at both ends. So those calls are left out too, like everything else it does.
 * What's handed to OpenSSL from here is still seen where it's made and used. */
const char *__tsan_default_suppressions(void);
const char *__tsan_default_suppressions(void) { return "called_from_lib:libcrypto.so\ncalled_from_lib:libssl.so\n"; }
#endif

_Thread_local uint8_t sl_unwinding;

/* An object's being let go of here, and this is in its `drop`: see `sl_free`. What let go of it expects that it's gone afterwards, and nothing else. So a `drop`
 * leaves `sl_unwinding` as it was: a panic there ends the program, and a cancel is noticed at the next wait after it, as after a `defer`. */
extern _Thread_local bool sl_draining;

bool sl_unwound(void) { return sl_unwinding != 0; }

/* Saves the callee-saved registers on this stack, stores the stack pointer, and resumes the other stack. */
#if defined(__aarch64__)

/* x19-x28, x29, x30 and the low halves of v8-v15, as AAPCS64 has it, in 20 words that keep the stack on 16 bytes. x18 belongs to the
 * platform on macOS, and is left alone. Returning goes to whatever's in x30, which for a new task is `task_entry`. */
#define SWITCH_SAVED_WORDS 20
#define SWITCH_RETURN_WORD 19

#ifdef __APPLE__
#define SWITCH_NAME "_sl_switch_stacks"
#define SWITCH_HEADER ".text\n.p2align 2\n.globl " SWITCH_NAME "\n"
#define SWITCH_FOOTER ""
#else
#define SWITCH_NAME "sl_switch_stacks"
#define SWITCH_HEADER ".text\n.p2align 2\n.globl " SWITCH_NAME "\n.type " SWITCH_NAME ",%function\n"
#define SWITCH_FOOTER ".size " SWITCH_NAME ",.-" SWITCH_NAME "\n.section .note.GNU-stack,\"\",%progbits\n.text\n"
#endif

__asm__(
    SWITCH_HEADER
    SWITCH_NAME ":\n"
    "    sub sp, sp, #160\n"
    "    stp d8, d9, [sp, #0]\n"
    "    stp d10, d11, [sp, #16]\n"
    "    stp d12, d13, [sp, #32]\n"
    "    stp d14, d15, [sp, #48]\n"
    "    stp x19, x20, [sp, #64]\n"
    "    stp x21, x22, [sp, #80]\n"
    "    stp x23, x24, [sp, #96]\n"
    "    stp x25, x26, [sp, #112]\n"
    "    stp x27, x28, [sp, #128]\n"
    "    stp x29, x30, [sp, #144]\n"
    "    mov x9, sp\n"
    "    str x9, [x0]\n"
    "    mov sp, x1\n"
    "    ldp d8, d9, [sp, #0]\n"
    "    ldp d10, d11, [sp, #16]\n"
    "    ldp d12, d13, [sp, #32]\n"
    "    ldp d14, d15, [sp, #48]\n"
    "    ldp x19, x20, [sp, #64]\n"
    "    ldp x21, x22, [sp, #80]\n"
    "    ldp x23, x24, [sp, #96]\n"
    "    ldp x25, x26, [sp, #112]\n"
    "    ldp x27, x28, [sp, #128]\n"
    "    ldp x29, x30, [sp, #144]\n"
    "    add sp, sp, #160\n"
    "    ret\n"
    SWITCH_FOOTER);

#elif !defined(SL_WASM)

#define SWITCH_SAVED_WORDS 6
#define SWITCH_RETURN_WORD 6

__asm__(
    ".text\n"
    ".globl sl_switch_stacks\n"
    ".type sl_switch_stacks,@function\n"
    "sl_switch_stacks:\n"
    "    pushq %rbp\n"
    "    pushq %rbx\n"
    "    pushq %r12\n"
    "    pushq %r13\n"
    "    pushq %r14\n"
    "    pushq %r15\n"
    "    movq %rsp, (%rdi)\n"
    "    movq %rsi, %rsp\n"
    "    popq %r15\n"
    "    popq %r14\n"
    "    popq %r13\n"
    "    popq %r12\n"
    "    popq %rbx\n"
    "    popq %rbp\n"
    "    ret\n"
    ".size sl_switch_stacks,.-sl_switch_stacks\n"
    ".section .note.GNU-stack,\"\",@progbits\n"
    ".text\n");

#else

/* WebAssembly can't reach its own call stack, so a switch is Binaryen's Asyncify (`wasm-opt --asyncify`, after linking): the task giving way unwinds all its
 * frames into a buffer and returns all the way out to `sl_wasm_drive`, which then rewinds the next task from its buffer by calling its first function again.
 * Asyncify doesn't see the C stack in linear memory, whose top is `__stack_pointer`, so each task keeps its own and that's switched here too.
 * A task's `sp` is its WasmFiber. Asyncify's two words, where it's got to and where the buffer ends, must come first. */
typedef struct WasmFiber {
    char *at, *end;
    char *buffer;
    void *c_sp; /* `__stack_pointer` where it gave way, or for a new task the top of its stack. NULL for `main`'s, which is already in place */
    void (*entry)(void); /* what the driver calls to start it, and calls again to rewind into it */
    bool started;
} WasmFiber;

/* Binaryen fills these in for a module that imports them, in place of the exports it would otherwise add. */
__attribute__((import_module("asyncify"), import_name("start_unwind"))) void asyncify_start_unwind(void *data);
__attribute__((import_module("asyncify"), import_name("stop_unwind"))) void asyncify_stop_unwind(void);
__attribute__((import_module("asyncify"), import_name("start_rewind"))) void asyncify_start_rewind(void *data);
__attribute__((import_module("asyncify"), import_name("stop_rewind"))) void asyncify_stop_rewind(void);

__asm__(
    ".globaltype __stack_pointer, i32\n"
    ".section .text.sl_wasm_get_sp,\"\",@\n"
    ".globl sl_wasm_get_sp\n"
    ".type sl_wasm_get_sp,@function\n"
    "sl_wasm_get_sp:\n"
    "    .functype sl_wasm_get_sp () -> (i32)\n"
    "    global.get __stack_pointer\n"
    "    end_function\n"
    ".section .text.sl_wasm_set_sp,\"\",@\n"
    ".globl sl_wasm_set_sp\n"
    ".type sl_wasm_set_sp,@function\n"
    "sl_wasm_set_sp:\n"
    "    .functype sl_wasm_set_sp (i32) -> ()\n"
    "    local.get 0\n"
    "    global.set __stack_pointer\n"
    "    end_function\n");
void *sl_wasm_get_sp(void);
void sl_wasm_set_sp(void *sp);

static WasmFiber wasm_main_fiber, *wasm_running = &wasm_main_fiber, *wasm_next;

int sl_wasm_main_argc;
char **sl_wasm_main_argv;
int sl_program_main(int argc, char **argv); /* the program's `main`, renamed by the compiler for a WASM build with tasks */

#ifdef SL_WASM_JSPI

/* With JavaScript Promise Integration, a browser or Node gives each task its own stack, with nothing rewritten after linking. A task gives way by calling
 * the page's `sloppy.switch`, wrapped in `WebAssembly.Suspending`, which suspends this stack and starts or resumes the other. A new task starts through
 * `sl_wasm_start`, which the page wraps in `WebAssembly.promising`, as it does `_start`. This file still switches the C stack in linear memory.
 * `fresh` says which it is, since the page can't tell: a task that has ended leaves a suspended stack behind for good, and the next task made gets its memory,
 * and so its address. */
__attribute__((import_module("sloppy"), import_name("switch"))) void sl_js_switch(void *from, void *to, int fresh);

__attribute__((noinline)) void sl_switch_stacks(void **save_sp, void *load_sp) {
    WasmFiber *self = wasm_running, *to = load_sp;
    *save_sp = self;
    self->c_sp = sl_wasm_get_sp();
    self->started = true; /* `main`'s never went through `sl_wasm_start` */
    sl_js_switch(self, to, !to->started);
    /* Back: whoever switched here left their own C stack pointer. */
    wasm_running = self;
    sl_wasm_set_sp(self->c_sp);
}

__attribute__((export_name("sl_wasm_start"))) void sl_wasm_start(WasmFiber *f) {
    wasm_running = f;
    f->started = true;
    sl_wasm_set_sp(f->c_sp);
    f->entry();
}

int main(int argc, char **argv) { return sl_program_main(argc, argv); }

#else

static bool wasm_rewinding;

/* Not instrumented itself, as Binaryen only does that for the function that calls `start_unwind`, and its callers. So a call to it is where a task stops, and where
 * it carries on: the driver calls it again on the way back in, and it's told it's rewinding. Inlined, its caller would be what isn't instrumented, and would
 * run again from its start on the way back in. */
__attribute__((noinline)) void sl_switch_stacks(void **save_sp, void *load_sp) {
    if (wasm_rewinding) {
        wasm_rewinding = false;
        asyncify_stop_rewind();
        return;
    }
    WasmFiber *self = wasm_running;
    *save_sp = self;
    wasm_next = load_sp;
    self->at = self->buffer;
    asyncify_start_unwind(self);
}

static int wasm_main_result;
static void wasm_main_entry(void) { wasm_main_result = sl_program_main(sl_wasm_main_argc, sl_wasm_main_argv); }

/* What every task's frames return to when it gives way, and the bottom of every stack. `wasm-opt` is told to leave this alone (asyncify-removelist). */
__attribute__((noinline)) void sl_wasm_drive(void) {
    WasmFiber *f = &wasm_main_fiber;
    for (;;) {
        wasm_running = f;
        if (f->started) {
            sl_wasm_set_sp(f->c_sp);
            wasm_rewinding = true;
            asyncify_start_rewind(f);
        } else {
            f->started = true;
            if (f->c_sp) sl_wasm_set_sp(f->c_sp);
        }
        f->entry();
        if (!wasm_next) return; /* `main` returned */
        asyncify_stop_unwind();
        f->c_sp = sl_wasm_get_sp();
        f = wasm_next;
        wasm_next = NULL;
    }
}

#define SL_WASM_MAIN_BUFFER (1024 * 1024)

int main(int argc, char **argv) {
    sl_wasm_main_argc = argc;
    sl_wasm_main_argv = argv;
    wasm_main_fiber.buffer = malloc(SL_WASM_MAIN_BUFFER);
    if (!wasm_main_fiber.buffer) abort();
    wasm_main_fiber.end = wasm_main_fiber.buffer + SL_WASM_MAIN_BUFFER;
    wasm_main_fiber.entry = wasm_main_entry;
    sl_wasm_drive();
    return wasm_main_result;
}

#endif /* SL_WASM_JSPI */

#endif

extern void sl_switch_stacks(void **save_sp, void *load_sp);

/* Reserved up front and committed as touched, so an idle task costs about 4 KiB whatever this says; this much is only address space.
 * It's enough for recursion about 3,400 calls deep at -O0 and 13,000 at -O2. SLOPPY_STACK_KB changes it. */
#ifdef SL_WASM
/* Allocated in full, as WASM memory only grows, with no guard: a quarter of it is the task's Asyncify buffer and the rest its C stack. */
#define DEFAULT_STACK_KB 256
#define GUARD_SIZE ((size_t)0)
#else
#define DEFAULT_STACK_KB 1024
/* Big enough that an ordinary frame can't jump over it. Generated code also gets -fstack-clash-protection for huge ones. */
#define GUARD_SIZE ((size_t)64 * 1024)
#endif
#define STACK_POOL_MAX 1024
/* The blocking pool starts with this many threads. Once the oldest job waiting has waited POOL_WAITED_NS, it starts as many more as there are jobs waiting, up to
 * as many as the CPUs the process may use. They're there for good once started, as a worker is. */
#define POOL_THREADS 4
#define POOL_WAITED_NS 2000000ull
#define MAX_EVENTS 256
#define SWEEP_NS 100000000ull
/* The least between two sweeps that a deadline about to pass brings forward, so many waits ending close together are swept together. */
#define SWEEP_SOON_NS 5000000ull
/* How long tasks that keep running can hold off looking at timers and sockets, however long each takes between parks. */
#define POLL_NS 1000000ull
/* How long tasks get each time a frame loop on this thread asks: a quarter of a frame at 60 Hz, so a producer that keeps going can't hold off the next frame. */
#define FRAME_TASKS_NS 4000000ull

typedef enum WaitKind { WAIT_NONE, WAIT_CHAN, WAIT_SLEEP, WAIT_JOIN, WAIT_BLOCKING, WAIT_FD } WaitKind;

struct SlTask {
    void *sp;
    char *stack; /* the mapping, with the guard at its low end. NULL for the main task, which is on the process's stack */
    SlClosure *fn;
    void (*c_fn)(void *); /* in place of `fn`, for what the runtime runs as a task itself, with nothing counted to leave behind */
    void *c_arg;
    SlTask *run_next;
    SlTask *scope_next, *scope_prev;
    SlScope *scope;
    SlScope *joining; /* the scope this task is waiting on, so cancelling can reach down through it */
    SlChan *wait_chan; /* NULL once it's been taken off the list, which on a shared channel can be by another thread */
    bool chan_promised; /* it was woken for an item that's being kept for it: set and read under the channel's lock, if it has one */
    SlChan *parked_on; /* which channel it's waiting on, whoever's taken it off the list since */
    struct Sched *home; /* where it's waiting, for whoever wakes it */
    SlTask *wait_next, *wait_prev;
    bool wait_sending;
    bool wait_counted; /* it's one of `shared_waiters`, as its channel was shared when it parked or went to another core since */
    struct SleepToken *sleep_token;
    int wait_fd;
    bool wait_write;
    uint64_t fd_deadline;
    SlTask *deadline_next, *deadline_prev;
    bool timed_out;
    WaitKind wait;
    bool runnable, cancelled;
    bool finished; /* it's run to its end, and only its stack is waiting to go: nothing may wake it or switch to it again */
    /* How many scopes this task owns whose tasks have panicked. It stops it like a cancel until those scopes have ended, but it's not
     * a cancel: catching the panic carries on, unless it was cancelled as well. */
    int interrupted;
    int shield; /* inside this many `defer`s, so cancelling only takes effect afterwards */
    int held; /* inside this many sl_hold_still, each of which is also one of `interrupted` */
    const char *held_where; /* the line that called the innermost of those */
    const char *held_why; /* what giving way there is a panic with. It's here so that only a program with something that holds a task has the text */
    uint8_t unwinding; /* sl_unwinding while it isn't running */
    SlString *panic;
    SlObj *locals; /* `TaskLocal`'s frames, which only ever get read through current_task, so a switch has nothing to do for them */
    int64_t shown; /* how deep it is in `__wireShown`, which a log's fields go through, where `Bytes` is its size: the task's own, as a type's `marshal` can wait */
    void *answering; /* the HTTP connection it's answering, if any: http.c's, which nothing here looks inside */ SL_BLOCKING_FIELDS
    const char *where; /* the line that started it, for the watchdog to say, or NULL for a thread's own task */
#ifdef SL_ASAN
    void *fake_stack;
    const void *stack_bottom;
    size_t stack_size;
#endif
#ifdef SL_TSAN
    void *fiber;
#endif
};

/* Owned by the timer. A cancelled sleep clears `task`, so a timer can outlive its task safely. A `Cancel`'s deadline has `cancel` instead, which
 * it clears the same way once nothing's running under it. */
typedef struct SleepToken {
    SlTask *task;
    SlCancel *cancel;
    struct SlCancelRun *run; /* which run under `cancel` this is the deadline of */
    struct SleepToken *next_free;
} SleepToken;

typedef struct Timer {
    uint64_t deadline;
    SleepToken *token;
} Timer;

struct Sched;

typedef struct PoolJob {
    void (*fn)(void *);
    void *arg;
    SlTask *task;
    struct Sched *home; /* whose done list it goes back on, as a task stays on the thread it started on */
    struct PoolJob *next;
    uint64_t queued_at; /* by the coarse clock */
} PoolJob;

/* One `parallelMap`, on the stack of the task waiting for it. Workers take the next item when they're free, which evens out the load without moving a task. */
typedef struct Run {
    SlClosure *body;
    SlObj *locals;
    const char *where; /* the line that asked, which each worker's task says it was started at */
    int64_t count, most; /* `most` is as many as a worker takes at once */
    _Atomic int64_t next;
    _Atomic int active; /* the workers still at it */
    _Atomic(SlString *) panic; /* the first, which moves to whoever's waiting */
    PoolJob done;
} Run;

#define MAX_WORKERS 256

typedef struct Worker {
    struct Sched *sched; /* set once it's running, under the pool's lock */
    _Atomic int load;
} Worker;

/* One `s.parallel`. Whoever started it has it in the scope's list. The worker has it from the message that starts it until the one saying it's done. A task on either
 * thread only ever touches its own half, so they talk through messages. */
typedef struct Remote {
    SlClosure *body;
    SlObj *locals;
    const char *where;
    struct Sched *home;
    Worker *worker;
    SlScope *scope; /* lent: it waits for this */
    struct SlRunning *running;
    struct Remote *scope_next, *scope_prev; /* on the home thread */
    SlTask *task; /* on the worker, while it's running */
    SlString *panic; /* the worker's until it says it's done */
    _Atomic bool cancel;
    _Atomic int refs;
} Remote;

/* What's waited on: all the runtime knows of a `Task<T>`. It's the home thread's alone. */
typedef struct SlRunning {
    SlObj h;
    bool finished;
    SlChan waiters; /* only for its list of who's waiting */
} SlRunning;

/* What another thread gives this one. Tasks don't move, so this is how anything gets onto a thread. They're taken in the order they were sent. */
typedef enum MessageKind { START_RUN, START_REMOTE, CANCEL_REMOTE, REMOTE_DONE, FIRE_CANCEL, WAKE_TASK, WAKE_FD } MessageKind;

typedef struct Message {
    MessageKind kind;
    int fd; /* for WAKE_FD, with which side of it, and as what it was registered */
    bool write;
    uint64_t epoch;
    Run *run;
    Remote *remote;
    SlCancel *cancel;
    SlTask *task;
    Worker *worker;
    struct Message *next;
} Message;

typedef struct FdState {
    SlTask *reader, *writer;
    SlCancel *gone; /* cancelled when the other end hangs up, and held until it's unwatched */
    bool read_ready, write_ready;
    bool hung_up; /* the other side is done sending: no further edge is coming, so waiting to read would wait forever */
    bool registered;
    bool shared; /* other threads wait on it too, so it's not this one's to close after a fork: see `sl_fd_join` */
    uint64_t epoch; /* which registering of the number this is, unique across threads, so a wake meant for one that's gone finds a different number here */
} FdState;

static SlTask main_task;
static _Thread_local SlTask *current_task = &main_task;
static _Thread_local SlTask *thread_task = &main_task; /* the one on this thread's own stack */

/* One scheduler per thread. It starts all zero, so it adds nothing to the binary however big it gets, and a thread that only ever runs C doesn't touch it. */
typedef struct Sched {
    SlTask *run_head, *run_tail;
    SlTask *finished;
    size_t stack_size;
    char *free_stacks[STACK_POOL_MAX];
    int free_stack_count;
    /* Of the stacks kept, the first `free_stack_clean` hold no pages, and `free_stack_low` is the fewest there have been since `stacks_looked_at`, so those have
       gone unused since then. See `stacks_idle`. */
    int free_stack_clean, free_stack_low;
    uint64_t stacks_looked_at;
    SleepToken *free_tokens;
    SlTask *free_tasks; /* reaped, through `run_next`, for the next spawn here: as many as there are stacks kept */
    int free_task_count;
    uint64_t next_poll;
    unsigned fs_here; /* file system calls answered without the pool, counted to decide how often they give way */

    Timer *timers;
    int timer_count, timer_cap;
    int cancelled_timers; /* in the heap, waiting for a deadline that doesn't matter any more */
    int sleepers;

    int reactor_fd; /* an epoll instance, or a kqueue */
    FdState *fds;
    int fd_cap;
    int fd_waiters;
    SlTask *deadlines; /* tasks waiting on a descriptor with a deadline, swept now and then rather than kept sorted */
    uint64_t next_sweep;

    /* What other threads hand this one: pushed by any of them and taken whole here, newest first, so no lock is shared between threads that don't talk.
     * Their own line, as other cores write it while this one runs. `wake_pending` says the reactor's been woken and hasn't looked yet, so the next
     * wake would be a wasted write. */
    _Alignas(64) _Atomic(PoolJob *) done;
    _Atomic(Message *) inbox;
    _Atomic bool wake_pending;
    _Alignas(64) int pool_pending;
    int wake_fd;
    bool wake_ready;
    bool signals_ready, reactor_ready;
    char *signal_stack;

    int jobs; /* on a worker, what it was given that hasn't finished, so that having nothing to do can be told from being stuck */
    int shared_waiters; /* tasks here waiting on a channel that another thread can wake */
    SlScope worker_scope;

    /* What the watchdog reads from its own thread: how many times this one has come back to choose what runs next, whether it's waiting with nothing
     * to run, and where the task it's running was started. Only this thread writes them, so a relaxed store is a plain one. */
    _Atomic unsigned turns;
    _Atomic bool waiting;
    _Atomic(const char *) running_where;
    bool watched;
    int tid; /* the system's number for this thread, for the watchdog to look it up by */
} Sched;

static _Thread_local Sched sched;

/* The blocking pool is the process's, whichever thread asks. Workers start under the same lock. */
static struct {
    pthread_mutex_t mutex;
    pthread_cond_t wake;
    pthread_cond_t worker_ready;
    PoolJob *head, *tail;
    int queued, idle, threads, most; /* jobs waiting for a thread, threads waiting for a job, threads, and how many there can be */
    int starting;                    /* threads that haven't got as far as waiting for a job, and will */
    bool started;
} pool = {.mutex = PTHREAD_MUTEX_INITIALIZER, .wake = PTHREAD_COND_INITIALIZER, .worker_ready = PTHREAD_COND_INITIALIZER};

#ifdef SL_SIM
/* A simulated test, `sim test "name" { }`. The clock is this one's, and only moves when no task can run, to the next timer. The seed picks which of the tasks that
 * can run goes next. So the same seed gives the same run, and a minute's wait takes no time. It's the thread a test starts on: what a test sends to another core runs
 * there on the real clock, and comes back when it does. Its sockets are further down. All of it is compiled only for a test program that has one, which `SL_SIM`
 * says, so no other program has any of it, or a branch asking whether it's in one. */
static _Thread_local struct {
    bool on, sockets; /* and whether it has any sockets, which is when the reactor has anything to say */
    uint64_t seed, state, now, began, runs;
} sim = {.now = 1000000000u}; /* not 0, which is how a deadline says there's none */

static bool sim_made(int fd);

/* SplitMix64: small, and the same numbers everywhere. */
static uint64_t sim_random(void) {
    uint64_t z = (sim.state += 0x9e3779b97f4a7c15u);
    z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9u;
    z = (z ^ (z >> 27)) * 0x94d049bb133111ebu;
    return z ^ (z >> 31);
}

uint64_t sl_sim_run(void) { return sim.on ? sim.runs : 0; }
uint64_t sl_sim_draw(void) { return sim_random(); }

/* `Now` follows it, from the start of 2000 at the start of each seed, so what a test prints or stores is the same each time too. */
static void sim_set_now(uint64_t now) {
    sim.now = now;
    sl_clock_hold(INT64_C(946684800000000000) + (int64_t)(sim.now - sim.began));
}
#endif

uint64_t sl_now_ns(void) {
#ifdef SL_SIM
    if (sim.on) return sim.now;
#endif
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

/* A huge number of milliseconds is a long time, rather than a time that wraps around into the past. */
uint64_t sl_deadline_ns(int64_t ns) {
    uint64_t now = sl_now_ns(), wait = ns <= 0 ? 0 : (uint64_t)ns;
    return wait > UINT64_MAX - now ? UINT64_MAX : now + wait;
}

static void die(const char *message) {
    fflush(stdout);
    fprintf(stderr, "sloppy: %s\n", message);
    if (sl_before_quick_exit) sl_before_quick_exit();
    _exit(101);
}

#ifdef SL_WASM
/* No signals and no guard pages: a stack that overflows runs into whatever is below it in memory. */
static void signals_init(void) {
    if (sched.signals_ready) return;
    sched.signals_ready = true;
    const char *size = getenv("SLOPPY_STACK_KB");
    size_t kb = size ? strtoul(size, NULL, 10) : 0;
    sched.stack_size = (kb >= 16 ? kb : DEFAULT_STACK_KB) * 1024;
}

static char *stack_get(void) {
    if (sched.free_stack_count > 0) return sched.free_stacks[--sched.free_stack_count];
    return aligned_alloc(16, sched.stack_size);
}

static void stack_put(char *stack) {
    if (sched.free_stack_count < STACK_POOL_MAX) {
        sched.free_stacks[sched.free_stack_count++] = stack;
    } else {
        free(stack);
    }
}

static int64_t stacks_idle(uint64_t now) {
    (void)now;
    return -1;
}
#else
static struct sigaction previous_segv, previous_bus;
static char signal_stack[64 * 1024]; /* the first thread's, and a worker has one of its own */
static bool fault_handler_set;

/* Overflowing a task's stack lands in its guard. Anything else goes back to whoever handled it before: ASan, or the default. */
static void on_fault(int sig, siginfo_t *info, void *context) {
    (void)context;
    char *at = info->si_addr;
    SlTask *t = current_task;
    if (t->stack && at >= t->stack && at < t->stack + GUARD_SIZE) {
        fflush(stdout);
        char text[200];
        int n = snprintf(text, sizeof text, "sloppy: stack overflow in a task, which has %zu KiB of stack. Too much recursion? SLOPPY_STACK_KB sets the size.\n", (sched.stack_size - GUARD_SIZE) / 1024);
        (void)!write(2, text, (size_t)n);
        _exit(101);
    }
    sigaction(sig, sig == SIGSEGV ? &previous_segv : &previous_bus, NULL);
}

static void signals_init(void) {
    if (sched.signals_ready) return;
    sched.signals_ready = true;
    const char *size = getenv("SLOPPY_STACK_KB");
    size_t kb = size ? strtoul(size, NULL, 10) : 0;
    sched.stack_size = (kb >= 16 ? kb : DEFAULT_STACK_KB) * 1024 + GUARD_SIZE;
    /* A fault comes on the thread that caused it, so each needs somewhere to run the handler when its stack is what overflowed. */
    sched.signal_stack = sl_worker_thread ? malloc(sizeof signal_stack) : signal_stack;
    if (!sched.signal_stack) abort();
    stack_t alt = {.ss_sp = sched.signal_stack, .ss_size = sizeof signal_stack};
    sigaltstack(&alt, NULL);
    if (fault_handler_set) return; /* workers only start from a thread that's already been through here */
    fault_handler_set = true;
    struct sigaction action = {.sa_sigaction = on_fault, .sa_flags = SA_SIGINFO | SA_ONSTACK};
    sigemptyset(&action.sa_mask);
    sigaction(SIGSEGV, &action, &previous_segv);
    sigaction(SIGBUS, &action, &previous_bus);
}

static char *stack_get(void) {
    if (sched.free_stack_count > 0) {
        char *stack = sched.free_stacks[--sched.free_stack_count];
        if (sched.free_stack_count < sched.free_stack_low) sched.free_stack_low = sched.free_stack_count;
        if (sched.free_stack_count < sched.free_stack_clean) sched.free_stack_clean = sched.free_stack_count;
#ifdef SL_ASAN
        /* The last task may have left redzones behind, if it ended in the middle of a frame. */
        __asan_unpoison_memory_region(stack + GUARD_SIZE, sched.stack_size - GUARD_SIZE);
#endif
        return stack;
    }
    char *stack = mmap(NULL, sched.stack_size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE | MAP_STACK, -1, 0);
    if (stack == MAP_FAILED) return NULL;
    if (mprotect(stack, GUARD_SIZE, PROT_NONE) != 0) {
        munmap(stack, sched.stack_size);
        return NULL;
    }
    return stack;
}

static void stack_put(char *stack) {
    if (sched.free_stack_count < STACK_POOL_MAX) {
        sched.free_stacks[sched.free_stack_count++] = stack;
    } else {
        munmap(stack, sched.stack_size);
    }
}

/*
 * A kept stack keeps the pages its last task touched, 8 KiB or more each, and a server that once had a thousand connections kept 8 MiB of them for good. So a
 * stack that's gone a second without being taken again gives its pages back, and keeps its mapping, which costs nothing. It's looked at only when there's nothing
 * to run, and a stack that's taken and put back within the second is left alone, so a server that keeps opening connections doesn't fault its stacks in again each
 * time. Returns how long until it wants another look, in ms, or -1 if every kept stack is clean.
 */
#define STACK_TRIM_GAP_NS 1000000000ull
static int64_t stacks_idle(uint64_t now) {
#ifdef SL_SIM
    if (sim.on) return -1; /* its clock only moves for what a test's own tasks wait for */
#endif
    if (sched.free_stack_count <= sched.free_stack_clean) {
        sched.stacks_looked_at = 0;
        return -1;
    }
    if (!sched.stacks_looked_at) {
        sched.stacks_looked_at = now;
        sched.free_stack_low = sched.free_stack_count;
        return (int64_t)(STACK_TRIM_GAP_NS / 1000000);
    }
    if (now - sched.stacks_looked_at < STACK_TRIM_GAP_NS) return (int64_t)((STACK_TRIM_GAP_NS - (now - sched.stacks_looked_at)) / 1000000 + 1);
    for (int i = sched.free_stack_clean; i < sched.free_stack_low; i++) {
        (void)madvise(sched.free_stacks[i] + GUARD_SIZE, sched.stack_size - GUARD_SIZE, MADV_DONTNEED);
    }
    if (sched.free_stack_low > sched.free_stack_clean) sched.free_stack_clean = sched.free_stack_low;
    sched.free_stack_low = sched.free_stack_count;
    if (sched.free_stack_count <= sched.free_stack_clean) {
        sched.stacks_looked_at = 0;
        return -1;
    }
    sched.stacks_looked_at = now;
    return (int64_t)(STACK_TRIM_GAP_NS / 1000000);
}
#endif

static void make_runnable(SlTask *t) {
    /* Anything still able to reach a finished task, such as a timer or a list it was never taken off, would run it on a stack that's been given away. And a thread only ever queues its own. */
    SL_INVARIANT(!t->runnable || !t->finished); /* a finished task is left marked as runnable, so this is only looked at on the way out below, and a wake that's wanted pays nothing for it */
    SL_INVARIANT_SLOW(!t->home || t->home == &sched);
    if (t->runnable) return;
    SL_INVARIANT_SLOW(!sched.run_head == !sched.run_tail && !(sched.run_tail && sched.run_tail->run_next));
    t->runnable = true;
    t->wait = WAIT_NONE;
    t->run_next = NULL;
    if (sched.run_tail) {
        sched.run_tail->run_next = t;
    } else {
        sched.run_head = t;
    }
    sched.run_tail = t;
}

/* A finished task's stack can't be released until we're off it, so whoever runs next does that. */
static void reap_finished(void) {
    while (sched.finished) {
        SlTask *done = sched.finished;
        sched.finished = done->run_next;
        SL_INVARIANT_SLOW(done != current_task); /* that would be the stack this is running on. Not in a release build, as this is part of every switch, and with it there clang made the switch a call */
        stack_put(done->stack);
#ifdef SL_TSAN
        __tsan_destroy_fiber(done->fiber);
#endif
#ifndef SL_ASAN /* which goes on seeing a use after free */
        if (sched.free_task_count < STACK_POOL_MAX) {
            done->run_next = sched.free_tasks;
            sched.free_tasks = done;
            sched.free_task_count++;
            continue;
        }
#endif
        free(done);
    }
}

/* A task's node is the one the run queue, waiters' lists and the deadline sweep walk, so one this thread let go of comes back first, zeroed as calloc's would be. */
static SlTask *task_alloc(void) {
    SlTask *t = sched.free_tasks;
    if (!t) return calloc(1, sizeof *t);
    sched.free_tasks = t->run_next;
    sched.free_task_count--;
    memset(t, 0, sizeof *t);
    return t;
}

static void switch_to(SlTask *next, bool finishing) {
    SlTask *self = current_task;
    /* The other side of what `make_runnable` let onto the queue: it's still a task that can run, it isn't the one giving way, and it was woken, not left marked as waiting for something that could wake it a second time. */
    SL_INVARIANT_SLOW(next != self && !next->finished && next->wait == WAIT_NONE && next->sp);
    self->unwinding = sl_unwinding;
    sl_unwinding = next->unwinding;
    current_task = next;
    atomic_store_explicit(&sched.running_where, next->where, memory_order_relaxed);
#ifdef SL_ASAN
    __sanitizer_start_switch_fiber(finishing ? NULL : &self->fake_stack, next->stack_bottom, next->stack_size);
#else
    (void)finishing;
#endif
#ifdef SL_TSAN
    if (!self->fiber) self->fiber = __tsan_get_current_fiber();
    __tsan_switch_to_fiber(next->fiber, 0);
#endif
    sl_switch_stacks(&self->sp, next->sp);
#ifdef SL_ASAN
    __sanitizer_finish_switch_fiber(self->fake_stack, NULL, NULL);
#endif
    reap_finished();
}

static bool chan_unpark(SlTask *t);

/* One per timed wait, made and let go of on the thread whose heap it's in, so they're kept on a list of that thread's, as many as were ever waiting at once,
 * as the runtime's other free lists keep their peak. */
static SleepToken *token_new(void) {
    SleepToken *token = sched.free_tokens;
    if (token) {
        sched.free_tokens = token->next_free;
    } else if (!(token = malloc(sizeof *token))) {
        abort();
    }
    *token = (SleepToken){0};
    return token;
}

static void token_free(SleepToken *token) {
#ifdef SL_ASAN
    free(token);
#else
    token->next_free = sched.free_tokens;
    sched.free_tokens = token;
#endif
}

static void timer_push(Timer t) {
    if (sched.timer_count == sched.timer_cap) {
        sched.timer_cap = sched.timer_cap ? sched.timer_cap * 2 : 64;
        sched.timers = realloc(sched.timers, (size_t)sched.timer_cap * sizeof(Timer));
        if (!sched.timers) abort();
    }
    int i = sched.timer_count++;
    while (i > 0 && sched.timers[(i - 1) / 2].deadline > t.deadline) {
        sched.timers[i] = sched.timers[(i - 1) / 2];
        i = (i - 1) / 2;
    }
    sched.timers[i] = t;
}

static void timer_sift_down(int i, Timer t) {
    for (;;) {
        int child = 2 * i + 1;
        if (child >= sched.timer_count) break;
        if (child + 1 < sched.timer_count && sched.timers[child + 1].deadline < sched.timers[child].deadline) child++;
        if (sched.timers[child].deadline >= t.deadline) break;
        sched.timers[i] = sched.timers[child];
        i = child;
    }
    sched.timers[i] = t;
}

static Timer timer_pop(void) {
    Timer top = sched.timers[0], last = sched.timers[--sched.timer_count];
    if (sched.timer_count > 0) timer_sift_down(0, last);
    SL_INVARIANT(sched.timer_count == 0 || sched.timers[0].deadline >= top.deadline); /* or the heap had one out of order, and something later has already been taken for the first */
    return top;
}

/* A cancelled sleep's timer can have a long way to go, so once they're most of the heap, they're cleared out. */
static void timer_cancelled(void) {
    if (++sched.cancelled_timers <= 64 || sched.cancelled_timers <= sched.timer_count / 2) return;
    int kept = 0;
    for (int i = 0; i < sched.timer_count; i++) {
        if (sched.timers[i].token->task || sched.timers[i].token->cancel) {
            sched.timers[kept++] = sched.timers[i];
        } else {
            token_free(sched.timers[i].token);
        }
    }
    sched.timer_count = kept;
    sched.cancelled_timers = 0;
    for (int i = kept / 2 - 1; i >= 0; i--) timer_sift_down(i, sched.timers[i]);
}

int64_t sl_timers_pending(void) { return sched.timer_count; }

/* A sleep, or a limit on how long a wait on a channel can last. */
static void timer_start(SlTask *t, int64_t ns) {
    SleepToken *token = token_new();
    SL_INVARIANT(!t->sleep_token && !t->finished); /* a task has one timer: a second would leave the first able to wake it out of whatever it waits for next */
    token->task = t;
    token->cancel = NULL;
    t->sleep_token = token;
    sched.sleepers++;
    timer_push((Timer){sl_deadline_ns(ns), token});
}

/* It stays in the heap until it's due or cleared out, with nobody to wake. */
static void timer_stop(SlTask *t) {
    if (!t->sleep_token) return;
    t->sleep_token->task = NULL;
    t->sleep_token = NULL;
    sched.sleepers--;
    timer_cancelled();
}

static void cancel_fire(SlCancel *c, uint8_t why);
static void cancel_run_timer_gone(SleepToken *token);

static void fire_timers(uint64_t now) {
    SL_INVARIANT(sched.timer_count == sched.sleepers + sched.cancelled_timers); /* every timer in the heap is someone's or is waiting to be cleared out, and each is counted in one place */
    /* Timers from cancelled sleeps are dropped here too. */
    while (sched.timer_count > 0 && (sched.timers[0].deadline <= now || (!sched.timers[0].token->task && !sched.timers[0].token->cancel))) {
        Timer t = timer_pop();
        if (t.token->cancel) {
            SlCancel *c = t.token->cancel;
            cancel_run_timer_gone(t.token);
            sched.sleepers--;
            cancel_fire(c, SL_CANCEL_TIMED_OUT);
        } else if (t.token->task) {
            SL_INVARIANT(t.token->task->sleep_token == t.token); /* what `timer_start` set on both sides */
            t.token->task->sleep_token = NULL;
            sched.sleepers--;
            /* If it was a limit on a wait, it comes off that, unless another thread has just taken it off and is telling it so. */
            if (chan_unpark(t.token->task)) make_runnable(t.token->task);
        } else {
            sched.cancelled_timers--;
        }
        token_free(t.token);
    }
}

static void deadline_add(SlTask *t) {
    t->deadline_prev = NULL;
    t->deadline_next = sched.deadlines;
    if (sched.deadlines) sched.deadlines->deadline_prev = t;
    sched.deadlines = t;
    /* One that ends before the next sweep brings it forward, so a wait of a millisecond isn't one of a hundred. */
    if (t->fd_deadline < sched.next_sweep) sched.next_sweep = t->fd_deadline;
}

static void deadline_remove(SlTask *t) {
    SL_INVARIANT(t->deadline_prev || sched.deadlines == t); /* it's on the list: taking one off twice would cut the list at wherever it used to be */
    if (t->deadline_prev) {
        t->deadline_prev->deadline_next = t->deadline_next;
    } else {
        sched.deadlines = t->deadline_next;
    }
    if (t->deadline_next) t->deadline_next->deadline_prev = t->deadline_prev;
}

static FdState *fd_state(int fd) {
    SL_INVARIANT(fd >= 0); /* a call that failed and wasn't looked at: -1 is the entry before the table */
    if (fd >= sched.fd_cap) {
        int cap = sched.fd_cap ? sched.fd_cap : 1024;
        while (cap <= fd) cap *= 2;
        sched.fds = realloc(sched.fds, (size_t)cap * sizeof(FdState));
        if (!sched.fds) abort();
        memset(sched.fds + sched.fd_cap, 0, (size_t)(cap - sched.fd_cap) * sizeof(FdState));
        sched.fd_cap = cap;
    }
    return &sched.fds[fd];
}

/* Takes a task off the descriptor it's waiting for and makes it runnable. */
static void fd_wake(SlTask *t) {
    FdState *f = fd_state(t->wait_fd);
    /* The other side of `sl_fd_wait`: the descriptor still says this is who's waiting. If it was forgotten or registered again meanwhile, the slot is someone else's, and clearing it would lose them. */
    SL_INVARIANT(t->wait == WAIT_FD && (t->wait_write ? f->writer : f->reader) == t);
    if (t->wait_write) {
        f->writer = NULL;
    } else {
        f->reader = NULL;
    }
    sched.fd_waiters--;
    if (t->fd_deadline) deadline_remove(t);
    t->fd_deadline = 0;
    make_runnable(t);
}

static void sweep_deadlines(uint64_t now) {
    SlTask *t = sched.deadlines;
    uint64_t soonest = 0;
    while (t) {
        SlTask *next = t->deadline_next;
        if (t->fd_deadline <= now) {
            t->timed_out = true;
            fd_wake(t);
        } else if (soonest == 0 || t->fd_deadline < soonest) {
            soonest = t->fd_deadline;
        }
        t = next;
    }
    /* The next is when the soonest of what's left ends, if that's before a sweep would come round anyway. */
    sched.next_sweep = now + SWEEP_NS;
    if (soonest && soonest < sched.next_sweep) sched.next_sweep = soonest > now + SWEEP_SOON_NS ? soonest : now + SWEEP_SOON_NS;
}

static void start_given(Message *given);

/* After the reactor's woken. Saying it can be woken again comes first, so whatever's pushed after the lists are taken wakes it, and whatever came before is taken.
 * These are all in one order with `sched_wake`'s, which is what that needs. */
static void collect_done(void) {
    atomic_store(&sched.wake_pending, false);
    PoolJob *done = atomic_exchange(&sched.done, NULL);
    Message *newest = atomic_exchange(&sched.inbox, NULL), *given = NULL;
    while (newest) { /* in the order they were sent */
        Message *m = newest;
        newest = m->next;
        m->next = given;
        given = m;
    }
    while (done) {
        PoolJob *next = done->next;
        sched.pool_pending--;
        SL_INVARIANT(done->task->wait == WAIT_BLOCKING); /* the job is on its task's stack, so the task has to have stayed where it was for as long as the job was out */
        make_runnable(done->task);
        done->task = NULL; /* so the task can tell this wake from any other */
        done = next;
    }
    if (given) start_given(given);
}

static void fd_ready(FdState *f, bool readable, bool writable, bool gone) {
    if (gone) {
        f->hung_up = true;
        if (f->gone) cancel_fire(f->gone, SL_CANCEL_CANCELLED);
    }
    if (readable) {
        f->read_ready = true;
        if (f->reader) fd_wake(f->reader);
    }
    if (writable) {
        f->write_ready = true;
        if (f->writer) fd_wake(f->writer);
    }
}

/* The watchdog's, which is further down. */
#define WATCH_MAX 260
#define WATCH_DEFAULT_MS 1000

static struct {
    pthread_mutex_t lock;
    pthread_cond_t wake;
    Sched *threads[WATCH_MAX];
    char names[WATCH_MAX][24];
    bool own_is_main[WATCH_MAX]; /* the thread's own task is `main`, and not one a worker only starts from */
    _Atomic int count;
    int workers;
    _Atomic bool asleep; /* until a scheduler stops waiting */
    bool started;
    uint64_t limit_ns; /* 0 is off */
} watch = {.lock = PTHREAD_MUTEX_INITIALIZER, .wake = PTHREAD_COND_INITIALIZER};

static void watch_waiting(bool waiting);
static void watch_add(void);

/* Both kinds of reactor say when a descriptor changes, not that it stays ready. */
#if defined(SL_WASM)

/* Nothing to watch: WASI preview 1 has no sockets a program can make, and nothing runs beside it to wake it, so waiting is sleeping until the next timer. */
static void reactor_create(void) { sched.reactor_fd = -1; }

static bool reactor_add(int fd) {
    (void)fd;
    return false;
}

static void reactor_wait(int timeout_ms) {
    if (timeout_ms <= 0) return;
    struct timespec wait = {timeout_ms / 1000, (long)(timeout_ms % 1000) * 1000000};
    nanosleep(&wait, NULL);
}

static void reactor_listen_for_pool(void) {}

static void reactor_wake(Sched *s) { (void)s; }

#elif defined(SL_USE_KQUEUE)

static void reactor_create(void) {
    sched.reactor_fd = kqueue();
    if (sched.reactor_fd < 0) die("can't create a kqueue");
    fcntl(sched.reactor_fd, F_SETFD, FD_CLOEXEC);
}

/* EV_CLEAR is the edge trigger. A receipt comes back for each, so only the half that matters has to work: a listener has nothing to say about writing. */
/* False if the reactor won't take it. */
static bool reactor_add(int fd) {
    struct kevent changes[2], results[2];
    EV_SET(&changes[0], fd, EVFILT_READ, EV_ADD | EV_CLEAR | EV_RECEIPT, 0, 0, NULL);
    EV_SET(&changes[1], fd, EVFILT_WRITE, EV_ADD | EV_CLEAR | EV_RECEIPT, 0, 0, NULL);
    const int n = kevent(sched.reactor_fd, changes, 2, results, 2, NULL);
    if (n < 0) return false;
    for (int i = 0; i < n; i++) {
        if (results[i].filter == EVFILT_READ && results[i].data != 0) return false;
    }
    return true;
}

static void reactor_wait(int timeout_ms) {
    struct kevent events[MAX_EVENTS];
    const struct timespec timeout = {timeout_ms / 1000, (long)(timeout_ms % 1000) * 1000000};
    if (timeout_ms != 0) watch_waiting(true);
    const int n = kevent(sched.reactor_fd, NULL, 0, events, MAX_EVENTS, timeout_ms < 0 ? NULL : &timeout);
    if (timeout_ms != 0) watch_waiting(false);
    for (int i = 0; i < n; i++) {
        if (events[i].filter == EVFILT_USER) {
            collect_done();
            continue;
        }
        FdState *f = fd_state((int)events[i].ident);
        if (events[i].filter == EVFILT_READ) {
            /* Only the read side says the other end is done: the write side says so as well once this end has shut down. */
            fd_ready(f, true, false, (events[i].flags & (EV_EOF | EV_ERROR)) != 0);
        } else {
            fd_ready(f, false, true, false);
        }
    }
}

static void reactor_listen_for_pool(void) {
    struct kevent event;
    EV_SET(&event, 0, EVFILT_USER, EV_ADD | EV_CLEAR, 0, 0, NULL);
    if (kevent(sched.reactor_fd, &event, 1, NULL, 0, NULL) != 0) die("can't add the pool's wake to the kqueue");
}

static void reactor_wake(Sched *s) {
    struct kevent event;
    EV_SET(&event, 0, EVFILT_USER, 0, NOTE_TRIGGER, 0, NULL);
    (void)!kevent(s->reactor_fd, &event, 1, NULL, 0, NULL);
}

#else

static void reactor_create(void) {
    sched.reactor_fd = epoll_create1(EPOLL_CLOEXEC);
    if (sched.reactor_fd < 0) die("can't create an epoll instance");
}

/* Edge-triggered, once per descriptor, so waiting costs no system calls beyond epoll_wait itself. */
/* False if the reactor won't take it. */
static bool reactor_add(int fd) {
    struct epoll_event event = {.events = EPOLLIN | EPOLLOUT | EPOLLRDHUP | EPOLLET, .data.fd = fd};
    return epoll_ctl(sched.reactor_fd, EPOLL_CTL_ADD, fd, &event) == 0;
}

static void reactor_wait(int timeout_ms) {
    struct epoll_event events[MAX_EVENTS];
    if (timeout_ms != 0) watch_waiting(true);
    const int n = epoll_wait(sched.reactor_fd, events, MAX_EVENTS, timeout_ms);
    if (timeout_ms != 0) watch_waiting(false);
    for (int i = 0; i < n; i++) {
        const int fd = events[i].data.fd;
        if (fd == sched.wake_fd && sched.wake_ready) {
            uint64_t count;
            (void)!read(sched.wake_fd, &count, sizeof count);
            collect_done();
            continue;
        }
        const uint32_t what = events[i].events;
        fd_ready(fd_state(fd), (what & (EPOLLIN | EPOLLRDHUP | EPOLLHUP | EPOLLERR)) != 0, (what & (EPOLLOUT | EPOLLHUP | EPOLLERR)) != 0, (what & (EPOLLRDHUP | EPOLLHUP | EPOLLERR)) != 0);
    }
}

static void reactor_listen_for_pool(void) {
    sched.wake_fd = eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK);
    if (sched.wake_fd < 0) die("can't create an eventfd");
    struct epoll_event event = {.events = EPOLLIN, .data.fd = sched.wake_fd};
    if (epoll_ctl(sched.reactor_fd, EPOLL_CTL_ADD, sched.wake_fd, &event) != 0) die("can't add the pool's eventfd to epoll");
}

static void reactor_wake(Sched *s) {
    const uint64_t one = 1;
    (void)!write(s->wake_fd, &one, sizeof one);
}

#endif

/* Another thread's reactor, after something's been pushed for it. A burst to a thread that's busy is one write: the first one sets `wake_pending`, and the rest see it
 * until that thread looks. */
static void sched_wake(Sched *to) {
    if (!atomic_exchange(&to->wake_pending, true)) reactor_wake(to);
}

/* A job that's come back, or a `Run` that's over, for the thread whose task is waiting for it. Once it's pushed that thread can run the task and the job, which is
 * on its stack, is gone, so it isn't touched again. */
static void done_push(Sched *home, PoolJob *job) {
    PoolJob *head = atomic_load_explicit(&home->done, memory_order_relaxed);
    do job->next = head;
    while (!atomic_compare_exchange_weak(&home->done, &head, job));
    sched_wake(home);
}

static void reactor_init(void) {
    if (sched.reactor_ready) return;
    sched.reactor_ready = true;
    reactor_create();
}

/* What wakes the reactor from outside the scheduler: the pool, or a signal, so it has to be usable from a handler. */
static void wake_listen(void) {
    if (sched.wake_ready) return;
    sched.wake_ready = true;
    reactor_init();
    reactor_listen_for_pool();
}

static _Atomic int stop_asked, stop_can_wake; /* set in a signal handler on one thread, and read on the others. `stop_asked` is the signal that asked first */
static _Atomic bool stop_said; /* set by `program.stop()`, apart from `stop_asked`, which only a signal sets, so forgetting this after a test can't lose a signal */
static _Atomic bool stop_watched;
static Sched *stop_sched; /* the thread that hears about stopping, which isn't a worker */
static SlChan stop_waiters; /* only for its list of who's waiting */

static void wake_one(SlTask **head, SlTask **tail);

/* From a signal handler: it's all a handler can do, and the scheduler does the rest when it next looks. */
static void wake_for_stop(void) {
    if (stop_can_wake) reactor_wake(stop_sched);
}

void sl_program_note_stop(int sig) {
    stop_asked = sig;
    wake_for_stop();
}

#ifndef SL_WASM /* which has no signals, so only `program.stop()` stops it */
static void on_stop_signal(int sig) {
    stop_asked = sig; /* the first, as this gives the signals back to the system */
    const int saved = errno;
    /* A second one ends the program there and then, in case what's stopping is stuck. */
    struct sigaction ordinary = {.sa_handler = SIG_DFL};
    sigemptyset(&ordinary.sa_mask);
    sigaction(SIGTERM, &ordinary, NULL);
    sigaction(SIGINT, &ordinary, NULL);
    wake_for_stop();
    errno = saved;
}
#endif

/* Whoever got there first keeps the signals, unless it's `import std/http`, which takes them with `sl_program_take_stop_signals`. Gooey has its own, and doesn't tell this,
 * since it doesn't need the scheduler. */
static void watch_for_stop(void) {
    if (!sl_worker_thread) {
        wake_listen();
        stop_sched = &sched;
        stop_can_wake = 1;
    }
    if (atomic_exchange(&stop_watched, true)) return;
#ifndef SL_WASM
    struct sigaction action = {.sa_handler = on_stop_signal, .sa_flags = SA_RESTART}, current;
    sigemptyset(&action.sa_mask);
    /* A handler that's only there to write out a buffer before dying gives way: stopping properly writes it out too. One that has the terminal passes them here. */
    for (int sig = SIGINT, i = 0; i < 2; i++, sig = SIGTERM) {
        if (sl_signal_passer && sl_signal_passer(sig, on_stop_signal, false)) continue;
        if (sigaction(sig, NULL, &current) == 0 && (current.sa_handler == SIG_DFL || current.sa_handler == sl_flushing_signal_handler)) sigaction(sig, &action, NULL);
    }
#endif
}

/* A server's: SIGTERM and SIGINT stop it whatever they were set to, as a shell starting it in the background ignores SIGINT, and Ctrl-C to its group should still
 * stop it. Not once a stop has been heard, when a second signal has to end the program. */
void sl_program_take_stop_signals(void) {
#ifndef SL_WASM
    if (stop_asked) return;
    atomic_store(&stop_watched, true);
    struct sigaction action = {.sa_handler = on_stop_signal, .sa_flags = SA_RESTART};
    sigemptyset(&action.sa_mask);
    if (!sl_signal_passer || !sl_signal_passer(SIGTERM, on_stop_signal, true)) sigaction(SIGTERM, &action, NULL);
    if (!sl_signal_passer || !sl_signal_passer(SIGINT, on_stop_signal, true)) sigaction(SIGINT, &action, NULL);
#endif
}

static void deliver_stop(void) {
    if ((!stop_asked && !stop_said) || sl_worker_thread) return;
    while (stop_waiters.receivers) wake_one(&stop_waiters.receivers, &stop_waiters.receivers_tail);
}

static bool can_write(int fd) {
#ifdef __APPLE__
    /* poll on macOS isn't reliable about terminals, and this is only ever stdout or stderr, so it's under FD_SETSIZE. */
    fd_set writable;
    FD_ZERO(&writable);
    FD_SET(fd, &writable);
    struct timeval now = {0, 0};
    return select(fd + 1, NULL, &writable, NULL, &now) == 1;
#endif
    struct pollfd p = {.fd = fd, .events = POLLOUT};
    return poll(&p, 1, 0) == 1 && p.revents == POLLOUT;
}

static bool stdout_waiting(void) {
#ifdef __APPLE__
    return stdout->_p > stdout->_bf._base;
#else
    return __fpending(stdout) > 0;
#endif
}

static SlTask *task_new(SlScope *s);

/* The scope of what this thread's scheduler starts for itself, which nothing waits for. */
static SlScope *own_scope(void) {
    sched.worker_scope.h.rc = 1;
    sched.worker_scope.h.flags = SL_IMMORTAL;
    sched.worker_scope.owner = thread_task;
    return &sched.worker_scope;
}

/* For `sl_idle`. It's called on the stack of a task that has already said what it's waiting for, or that has finished, so it can't wait for anything else. */
static bool run_on_own_task(void (*f)(void *), void *arg) {
    SlTask *t = task_new(own_scope());
    if (!t) return false;
    /* Whoever happened to be parking has nothing to do with it. */
    sl_release(t->locals);
    t->locals = NULL;
    t->c_fn = f;
    t->c_arg = arg;
    return true;
}

static int64_t pool_look(void);

/* Wakes whoever is due, and if `block`, waits until someone is. */
static void poll_reactor(bool block) {
    reactor_init();
    uint64_t now = sl_now_ns();
    fire_timers(now);
    if (sched.deadlines && now >= sched.next_sweep) sweep_deadlines(now);

    int timeout = 0;
    int64_t idle_ms = block && !sched.run_head ? sl_idle(run_on_own_task) : -1;
    if (block && !sched.run_head) {
        const int64_t stacks_ms = stacks_idle(now);
        if (stacks_ms >= 0 && (idle_ms < 0 || stacks_ms < idle_ms)) idle_ms = stacks_ms;
    }
    if (sched.pool_pending > 0) {
        const int64_t pool_ms = pool_look();
        if (pool_ms >= 0 && (idle_ms < 0 || pool_ms < idle_ms)) idle_ms = pool_ms;
    }
    if (block && !sched.run_head) {
        uint64_t wake_at = sched.timer_count > 0 ? sched.timers[0].deadline : 0;
        if (sched.deadlines && (wake_at == 0 || sched.next_sweep < wake_at)) wake_at = sched.next_sweep;
        /* Rounded up, so it can't spin in the last millisecond. Past what an int holds, it wakes early and looks again. */
        uint64_t ms = wake_at > now ? (wake_at - now) / 1000000 + 1 : 0;
        timeout = wake_at == 0 ? -1 : (ms > INT_MAX ? INT_MAX : (int)ms);
        if (idle_ms >= 0 && (timeout < 0 || idle_ms < timeout)) timeout = (int)idle_ms;
        /* Nothing to do for now, maybe for a long time, so whoever's on the other end of a pipe gets what's been printed, such as a server's port. Printing pays nothing for this. */
        if ((sl_worker_thread ? sl_worker_printed : stdout_waiting()) && can_write(STDOUT_FILENO)) {
            fflush(stdout);
            sl_worker_printed = false;
        }
    }

    reactor_wait(timeout);
    deliver_stop();
    if (timeout != 0) {
        now = sl_now_ns();
        fire_timers(now);
        if (sched.deadlines && now >= sched.next_sweep) sweep_deadlines(now);
    }
    sched.next_poll = now + POLL_NS;
}

#ifdef SL_SIM
/* Takes one of the tasks that can run, whichever the seed says. */
static SlTask *sim_take(void) {
    uint64_t count = 0;
    for (SlTask *t = sched.run_head; t; t = t->run_next) count++;
    SlTask *before = NULL, *taken = sched.run_head;
    for (uint64_t skip = sim_random() % count; skip > 0; skip--) {
        before = taken;
        taken = taken->run_next;
    }
    if (before) {
        before->run_next = taken->run_next;
    } else {
        sched.run_head = taken->run_next;
    }
    if (sched.run_tail == taken) sched.run_tail = before;
    return taken;
}

static void sim_stuck(void) {
    static char why[160];
    snprintf(why, sizeof why, "deadlock in a simulated test, with seed %llu: every task is waiting, and nothing can wake them", (unsigned long long)sim.seed);
    die(why);
}

/* What `schedule` does in a simulated test. */
static void sim_schedule_next(bool finishing) {
    SlTask *self = current_task;
    for (;;) {
        /* Its sockets are the system's, so the reactor knows which have changed, and it's asked without waiting: what's there to read is already there. */
        if (sim.sockets) reactor_wait(0);
        fire_timers(sim.now);
        if (sched.deadlines) sweep_deadlines(sim.now);
        if (sched.run_head) {
            SlTask *next = sim_take();
            next->runnable = false;
            if (next != self) switch_to(next, finishing);
            return;
        }
        /* What another core was sent is waited for where the clock stands, so a limit on it never runs out first: a task waiting on a shared channel, or on
         * `Task.wait()` or `parallelMap`, which are counted as the pool's. In a simulated test the pool's own calls are made where they are, so nothing else is. */
        if (sched.shared_waiters > 0 || sched.pool_pending > 0) {
            reactor_init();
            reactor_wait(-1);
            continue;
        }
        /* Nothing can run, so the clock moves to the first thing anyone's waiting for: a timer, or the limit on a socket. `fire_timers` has left a live
         * timer at the front. */
        uint64_t next = sched.timer_count > 0 ? sched.timers[0].deadline : 0;
        for (SlTask *t = sched.deadlines; t; t = t->deadline_next) {
            if (next == 0 || t->fd_deadline < next) next = t->fd_deadline;
        }
        if (next == 0) sim_stuck();
        if (next > sim.now) sim_set_now(next);
    }
}
#endif

/* Whether the reactor's due a look, which every turn asks. Linux's coarse clock is the time at the kernel's last tick, read in 3 ns where the exact one takes 16, and
 * a switch takes about 25 all told. So a look can come a tick late: 1 ms at the usual HZ=1000, and 4 ms at 250. */
static uint64_t coarse_now(void) {
#if defined(__linux__) && defined(CLOCK_MONOTONIC_COARSE) && !defined(SL_WASM)
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC_COARSE, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
#else
    return sl_now_ns();
#endif
}

static bool poll_due(void) { return coarse_now() >= sched.next_poll; }

static void schedule(bool finishing);

/* Something's `drop` waits, and only that task is in it. What another lets go of meanwhile goes there and then, as what the first waits for can be just that. */
__attribute__((cold, noinline)) static void schedule_in_drop(void) {
    SlTask *t = current_task;
    sl_draining = false;
    t->shield++; /* a cancel mustn't wake it, as `cancel_due` says there's none, and it would take what it waits for to be there */
    schedule(false);
    t->shield--;
    sl_draining = true;
}

/* Runs the next task. Comes back when this one is resumed, and never if `finishing`. */
static void schedule(bool finishing) {
    if (SL_UNLIKELY(sl_draining)) {
        schedule_in_drop();
        return;
    }
    SlTask *self = current_task;
    atomic_store_explicit(&sched.turns, atomic_load_explicit(&sched.turns, memory_order_relaxed) + 1, memory_order_relaxed);
#ifdef SL_SIM
    if (sim.on) {
        sim_schedule_next(finishing);
        return;
    }
#endif
    for (;;) {
        /* Tasks that keep yielding mustn't starve timers and sockets, however long each takes and however few there are. */
        if (poll_due()) poll_reactor(false);
        SlTask *next = sched.run_head;
        if (next) {
            /* Here and not only in the switch, as it can be this task's own turn again. What parks checks the first of these for itself in every build, as it's cheaper there than once a switch. */
            SL_INVARIANT_SLOW(next->wait == WAIT_NONE && next->runnable && (next->run_next || sched.run_tail == next));
            sched.run_head = next->run_next;
            if (!sched.run_head) sched.run_tail = NULL;
            next->runnable = false;
            if (next != self) switch_to(next, finishing);
            return;
        }
        /* These say whether anything's still coming. One that went below zero would never read as zero again, and a stuck program would wait for good instead of saying so. */
        SL_INVARIANT((sched.sleepers | sched.fd_waiters | sched.pool_pending | sched.shared_waiters | sched.jobs) >= 0);
        /* A worker with nothing given to it is only waiting to be given something. */
        const bool could_be_given = sl_worker_thread && sched.jobs == 0;
        if (!could_be_given && sched.sleepers == 0 && sched.fd_waiters == 0 && sched.pool_pending == 0 && sched.shared_waiters == 0 && (sl_worker_thread || !stop_waiters.receivers)) {
            die("deadlock: every task is waiting, and nothing can wake them");
        }
        poll_reactor(true);
    }
}

/* A `drop` waits with a cancel due, which it can't unwind for, so it goes on waiting. In what's given to `update` it can't do that either. */
__attribute__((cold, noinline)) static bool cancel_in_drop(void) {
    if (current_task->held > 0) sl_panic(current_task->held_where, current_task->held_why);
    return false;
}

/* If this task has been cancelled, starts it unwinding. Every blocking operation checks this before and after parking. */
static bool cancel_due(void) {
    SlTask *t = current_task;
    if ((!t->cancelled && !t->interrupted) || t->shield > 0) return false;
    if (sl_unwinding == SL_UNWIND_NONE) {
        if (SL_UNLIKELY(sl_draining)) return cancel_in_drop();
        sl_unwinding = SL_UNWIND_CANCEL;
    }
    return true;
}

/* If nothing's reading stderr, the message is dropped rather than every task waiting for it. Up to PIPE_BUF, a write to a pipe that says
 * it's writable doesn't block, and doesn't mix with anyone else's. */
static void report_panic(const char *where, const char *why, int len) {
    if (can_write(STDOUT_FILENO)) fflush(stdout);
    char text[PIPE_BUF];
    int n = snprintf(text, sizeof text, "%s: panic: %.*s\n", where, len, why);
    if (sl_starting && n > 0 && n < (int)sizeof text) n += snprintf(text + n, sizeof text - (size_t)n, "while starting `%s`, before `main`\n", sl_starting);
    if (n >= (int)sizeof text) {
        n = (int)sizeof text - 1;
        text[n - 1] = '\n';
    }
    if (n > 0 && can_write(STDERR_FILENO)) (void)!write(STDERR_FILENO, text, (size_t)n);
    sl_print_trace();
}

/* Starts this task unwinding with `panic`, which has been said already, and which this takes. If it's unwinding with one, that stays the one. In a `drop` it can't
 * unwind, so the program ends, as with a panic that nothing catches. */
static void unwind_with(SlString *panic) {
    if (SL_UNLIKELY(sl_draining)) {
        sl_release(panic);
        fflush(stdout);
        exit(101);
    }
    SlTask *t = current_task;
    if (t->panic) {
        sl_release(panic);
    } else {
        t->panic = panic;
    }
    sl_unwinding = SL_UNWIND_PANIC;
}

void sl_panic_soft(const char *where, const char *why) {
    report_panic(where, why, (int)strlen(why));
    unwind_with(sl_string_copy(why, (int64_t)strlen(why)));
}

void sl_panic_quiet(const char *where, const char *why) {
    (void)where;
    sl_print_trace();
    unwind_with(sl_string_copy(why, (int64_t)strlen(why)));
}

extern void (*sl_panic_soft_hook)(const char *where, const char *why);
extern int (*sl_frame_tasks_hook)(int64_t wait_ms, int64_t *due_ms, int *reactor_fd);
static int frame_tasks(int64_t wait_ms, int64_t *due_ms, int *reactor_fd);
__attribute__((constructor)) static void checks_panic_softly(void) {
    sl_panic_soft_hook = sl_panic_soft;
    sl_frame_tasks_hook = frame_tasks;
}

void sl_panic_string_soft(const char *where, SlString *why) {
    report_panic(where, why->bytes, (int)why->len);
    unwind_with(why);
}

SlString *sl_take_panic(void) {
    SL_INVARIANT(!sl_draining); /* a panic in a `drop` has ended the program, so this one is from before it, and what it unwinds isn't done unwinding */
    SlTask *t = current_task;
    SlString *message = t->panic;
    t->panic = NULL;
    sl_unwinding = SL_UNWIND_NONE;
    return message;
}

/* A panic being unwound is put aside with the flag, so that a `catchPanic` in the cleanup can only catch what the cleanup itself did. Inside `sl_hold_still` it
 * doesn't put off a cancel, as nothing there may wait. */
SlDefer sl_defer_begin(void) {
    SlTask *t = current_task;
    SlDefer saved = {sl_unwinding, t->panic};
    sl_unwinding = SL_UNWIND_NONE;
    t->panic = NULL;
    if (t->held == 0) t->shield++;
    return saved;
}

/* Called, not copied, where the runtime uses it, as the generated code does: it's never somewhere a call costs anything, and each copy cost about 40 bytes. */
__attribute__((noinline)) void sl_defer_end(SlDefer saved) {
    SlTask *t = current_task;
    if (t->held == 0) t->shield--;
    /* The first panic wins. A new one in the cleanup still takes over from a cancel, and so does a cancel inside `sl_hold_still`, where it means the cleanup
     * waited, for `sl_hold_still` to say so. */
    if (saved.panic) {
        sl_release(t->panic);
        t->panic = saved.panic;
    }
    if (sl_unwinding != SL_UNWIND_PANIC && (t->held == 0 || saved.unwinding != SL_UNWIND_NONE)) sl_unwinding = saved.unwinding;
}

/* Takes `message`, which goes after whatever `to` has been sent already. */
static void post(Sched *to, Message message);

bool sl_tasks_finish(void) {
    bool panicked = sl_unwinding == SL_UNWIND_PANIC;
    sl_release(main_task.panic);
    main_task.panic = NULL;
    sl_unwinding = SL_UNWIND_NONE;
    main_task.cancelled = false;
    main_task.interrupted = 0;
    return panicked;
}

static void scope_cancel(SlScope *s);

/* A channel that's gone to another core can have tasks of any thread on its lists. Each lock covers a set of channels, since what's under it is short and nothing
 * holding one takes another. A channel on one thread never takes it. */
#define CHAN_LOCKS 64
static pthread_mutex_t chan_locks[CHAN_LOCKS] = {[0 ... CHAN_LOCKS - 1] = PTHREAD_MUTEX_INITIALIZER};

static pthread_mutex_t *chan_lock_of(SlChan *c) { return &chan_locks[sl_hash_int((uintptr_t)c) & (CHAN_LOCKS - 1)]; }

static bool chan_lock_take(SlChan *c) {
    const bool shared = (c->h.flags & SL_SHARED) != 0;
    if (shared) pthread_mutex_lock(chan_lock_of(c));
    return shared;
}

static void chan_lock_give(SlChan *c, bool taken) {
    if (taken) pthread_mutex_unlock(chan_lock_of(c));
}

/* In constant time, so cancelling many waiting tasks stays linear. */
static void remove_chan_waiter(SlTask *t) {
    SlChan *c = t->wait_chan;
    if (!c) return;
    SlTask **head = t->wait_sending ? &c->senders : &c->receivers;
    SlTask **tail = t->wait_sending ? &c->senders_tail : &c->receivers_tail;
    if (t->wait_prev) {
        t->wait_prev->wait_next = t->wait_next;
    } else {
        *head = t->wait_next;
    }
    if (t->wait_next) {
        t->wait_next->wait_prev = t->wait_prev;
    } else {
        *tail = t->wait_prev;
    }
    t->wait_chan = NULL;
}

/* True if the task is off whatever it was waiting on, so this can wake it. False if another thread has already taken it off a shared channel and sent a message saying
 * so. Then the message wakes it, or the task could be gone by the time the message gets here. */
static bool chan_unpark(SlTask *t) {
    SlChan *c = t->parked_on;
    if (!c) return true;
    const bool shared = chan_lock_take(c);
    const bool here = t->wait_chan != NULL;
    remove_chan_waiter(t);
    chan_lock_give(c, shared);
    return here || !shared;
}

/* If a task can be interrupted where it's parked, wakes it to unwind. */
static void interrupt_task(SlTask *t) {
    if (t->shield > 0) return;
    switch (t->wait) {
    case WAIT_CHAN:
        if (!chan_unpark(t)) break;
        timer_stop(t);
        make_runnable(t);
        break;
    case WAIT_SLEEP:
        timer_stop(t);
        make_runnable(t);
        break;
    case WAIT_FD:
        fd_wake(t);
        break;
    case WAIT_JOIN:
        /* It has to keep waiting for its own tasks, which are cancelled with it. */
        scope_cancel(t->joining);
        break;
    case WAIT_BLOCKING: SL_BLOCKING_TOLD(t); /* a running call can't be interrupted; it sees the flag when it returns, and C that asks is told now */
    case WAIT_NONE:
        break;
    }
}

static void remote_cancel(Remote *r);

static void scope_cancel(SlScope *s) {
    s->cancelled = true;
    for (SlTask *t = s->first; t; t = t->scope_next) {
        t->cancelled = true;
        interrupt_task(t);
    }
    for (Remote *r = s->remotes; r; r = r->scope_next) remote_cancel(r);
}

typedef struct SlOnEnd {
    struct SlOnEnd *next;
    SlClosure *f;
} SlOnEnd;

static void scope_drop(SlObj *o) {
    SlScope *s = (SlScope *)o;
    sl_release(s->panic);
    while (s->on_end) {
        SlOnEnd *e = s->on_end;
        s->on_end = e->next;
        sl_release(e->f);
        free(e);
    }
}

void sl_scope_on_end(SlScope *s, SlClosure *f) {
    SlOnEnd *e = s->left ? NULL : malloc(sizeof *e);
    if (!e) {
        sl_release(f);
        sl_panic_soft(sl_where, s->ended ? "`onEnd` on a scope that has already ended" : s->left ? "`onEnd` on a scope that is ending" : "no memory for `onEnd`");
        return;
    }
    e->f = f;
    e->next = s->on_end;
    s->on_end = e;
}

/* Each is run as a `defer` is: while unwinding, with that put aside, and not cut short by a cancel. So one that panics doesn't stop the rest, and which panic
 * comes out is what it would be for a `defer`: the owner's own over one here, and one here over one of the scope's tasks. Says whether that left the owner
 * panicking, which ends the scope as an early way out does. */
static bool scope_run_on_end(SlScope *s) {
    while (s->on_end) {
        SlOnEnd *e = s->on_end;
        s->on_end = e->next;
        SlDefer saved = sl_defer_begin();
        SL_CLOSURE_RUN(e->f);
        sl_defer_end(saved);
        sl_release(e->f);
        free(e);
    }
    return sl_unwinding == SL_UNWIND_PANIC;
}

SlScope *sl_scope_new(void) {
    SlScope *s = sl_alloc(sizeof(SlScope), scope_drop);
    s->owner = current_task;
    return s;
}

static void task_entry(void);

/* Out of memory, a server can fail this for every incoming connection, so it says so at most once a second. */
static void spawn_failed(void) {
    static const char WHY[] = "can't map a stack for another task";
    static _Thread_local uint64_t reported_at;
    uint64_t now = sl_now_ns();
    if (now - reported_at >= 1000000000ull) {
        reported_at = now;
        report_panic(sl_where, WHY, sizeof WHY - 1);
    }
    unwind_with(sl_string_copy(WHY, sizeof WHY - 1));
}

size_t sl_task_stack_size(void) {
    signals_init();
    return sched.stack_size;
}

/* A task in `s`, ready to run what's put in it, or NULL with nothing done if there's no memory for it. */
static SlTask *task_new(SlScope *s) {
    signals_init();
    watch_add(); /* only now can a task here keep another waiting */
    char *stack = stack_get();
    SlTask *t = stack ? task_alloc() : NULL;
    if (!t) {
        if (stack) stack_put(stack);
        return NULL;
    }
    t->stack = stack;
    t->scope = s;
    t->home = &sched; /* from the start, so `make_runnable` can tell whose it is before it has ever waited on a channel */
    t->locals = current_task->locals;
    sl_retain(t->locals);
    /* Even in a cancelled scope it runs, up to its first blocking point: its closure may have been handed something to clean up. */
    t->cancelled = s->cancelled;
    /* The top is 16-byte aligned; after popping six registers and returning, rsp is 8 mod 16, as at any function's entry. */
    /* What a switch restores, with nothing in it but where to go. On x86-64 that sits one word below the top, which leaves the stack as a function expects it at its start. */
#if defined(SL_WASM)
    /* The fiber, then its Asyncify buffer, then its C stack, which grows down from the top. */
    WasmFiber *fiber = (WasmFiber *)stack;
    const size_t buffer = sched.stack_size / 4;
    *fiber = (WasmFiber){.buffer = stack + sizeof *fiber, .end = stack + sizeof *fiber + buffer, .c_sp = stack + (sched.stack_size & ~(size_t)15), .entry = task_entry};
    fiber->at = fiber->buffer;
    t->sp = fiber;
#else
    void **top = (void **)(stack + sched.stack_size);
#if defined(__aarch64__)
    void **saved = top - SWITCH_SAVED_WORDS;
#else
    void **saved = top - 2 - SWITCH_SAVED_WORDS;
#endif
    for (int i = 0; i < SWITCH_SAVED_WORDS; i++) saved[i] = NULL;
    saved[SWITCH_RETURN_WORD] = (void *)task_entry;
    t->sp = saved;
#endif
#ifdef SL_ASAN
    t->stack_bottom = stack + GUARD_SIZE;
    t->stack_size = sched.stack_size - GUARD_SIZE;
#endif
#ifdef SL_TSAN
    t->fiber = __tsan_create_fiber(0);
#endif
    t->scope_next = s->first;
    if (s->first) s->first->scope_prev = t;
    s->first = t;
    s->active++;
    make_runnable(t);
    return t;
}

void sl_scope_spawn(SlScope *s, SlClosure *task) {
    if (s->ended) {
        sl_release(task);
        sl_panic_soft(sl_where, "this scope has already ended");
        return;
    }
    SlTask *t = task_new(s);
    if (!t) {
        sl_release(task);
        spawn_failed();
        return;
    }
    t->fn = task;
    t->where = sl_where; /* the generated code says where `spawn` was called */
}

/* Takes `panic`. Its siblings can't succeed without it, and whoever owns the scope is told when it ends. */
static void scope_took_panic(SlScope *s, SlString *panic) {
    scope_cancel(s);
    if (s->panic) {
        sl_release(panic);
    } else {
        s->panic = panic;
    }
    SlTask *owner = s->owner;
    if (!(owner->wait == WAIT_JOIN && owner->joining == s) && !s->interrupted_owner) {
        s->interrupted_owner = true;
        owner->interrupted++;
        interrupt_task(owner);
    }
}

static void task_finish(SlTask *t) {
    SlScope *s = t->scope;
    /* Its scope is still waiting for it and counts it, and it leaves nothing behind that could wake it: no timer, no place on a channel's list, no deadline on a descriptor. */
    SL_INVARIANT(!s->ended && s->active > 0);
    SL_INVARIANT(!t->sleep_token && !t->wait_chan && !t->runnable);
    SL_INVARIANT_SLOW(!t->finished && !t->fd_deadline);
    t->finished = t->runnable = true; /* never queued again: it's what `make_runnable` goes by to look at `finished` at all */
    if (t->scope_prev) {
        t->scope_prev->scope_next = t->scope_next;
    } else {
        s->first = t->scope_next;
    }
    if (t->scope_next) t->scope_next->scope_prev = t->scope_prev;
    s->active--;
    if (t->panic) scope_took_panic(s, t->panic);
    if (s->active == 0 && s->owner->wait == WAIT_JOIN && s->owner->joining == s) make_runnable(s->owner);
    /* Still on its stack, so whoever runs next frees that. */
    t->run_next = sched.finished;
    sched.finished = t;
}

static void task_entry(void) {
#ifdef SL_ASAN
    const void *bottom;
    size_t size;
    __sanitizer_finish_switch_fiber(NULL, &bottom, &size);
    /* A thread's own task's first switch is always to a new task, since nothing else exists yet. */
    if (!thread_task->stack_bottom) {
        thread_task->stack_bottom = bottom;
        thread_task->stack_size = size;
    }
#endif
    reap_finished();
    SlTask *t = current_task;
    if (t->c_fn) {
        t->c_fn(t->c_arg);
    } else {
        SL_CLOSURE_RUN(t->fn);
        sl_release(t->fn);
    }
    sl_release(t->locals);
    t->locals = NULL; /* it can go on looking for work while it's finishing, and anything it starts then would inherit this */
    sl_unwinding = SL_UNWIND_NONE;
    task_finish(t);
    schedule(true);
    abort(); /* a finished task is never resumed */
}

void sl_scope_cancel(SlScope *s) { scope_cancel(s); }

SlTask *sl_current_task(void) { return current_task; }
void *sl_task_answering(SlTask *t) { return t->answering; }
void sl_task_set_answering(SlTask *t, void *conn) { t->answering = conn; }
bool sl_task_held(void) { return current_task->held > 0; }

/* Being interrupted is what every blocking operation already looks at, before and after parking, so it stops at the first of them and unwinds back to here, and what's in
 * a `defer` around this doesn't get to wait either. Nor does one in `f`, whose cancel `sl_defer_end` lets go on to here. */
void sl_hold_still(SlClosure *f) {
    /* An array, so that it's left out of a program that never gets here; a literal would stay with the rest. */
    static const char WHY[] = "what's given to `update` can't give way: it slept, or used a channel or something else that waits, and another task would have changed this `Atom` and had that lost";
    SlTask *t = current_task;
    const int shield = t->shield;
    const char *const called_at = sl_where, *const outer = t->held_where;
    t->shield = 0;
    t->interrupted++;
    t->held++;
    t->held_where = called_at;
    t->held_why = WHY;
    SL_CLOSURE_RUN(f);
    t->held_where = outer;
    t->held--;
    t->interrupted--;
    t->shield = shield;
    /* Unwinding as a cancel here means `f` gave way, which is a panic. A task that really is being cancelled goes on unwinding as a cancel, and so does one that
     * something outside this still interrupts, which says what happened when the unwinding reaches it. */
    if (sl_unwinding == SL_UNWIND_CANCEL && !t->interrupted && !t->cancelled) sl_panic_soft(called_at, WHY);
}

void sl_panic_held(SlString *why) { sl_panic_string_soft(current_task->held_where, why); }

/* One `c.run(...)`, on the stack of the task running it. */
typedef struct SlCancelRun {
    SlTask *task;
    Sched *home;
    SleepToken *timer; /* for the deadline, while this is running */
    struct SlCancelRun *next, *prev;
    bool fired;
} SlCancelRun;

SlCancel *sl_cancel_new(int64_t ns) {
    SlCancel *c = sl_alloc(sizeof(SlCancel), NULL);
    if (ns >= 0) c->deadline_ns = sl_deadline_ns(ns);
    return c;
}

/* How long `c` has left on sl_now_ns's clock, or -1 with no deadline, for a library that tells a server when to give up. Checked here rather than at
 * cancel time, so a caller that asks just as the deadline passes gets 0 rather than a deadline that's already gone but unreported. */
int64_t sl_cancel_due(SlCancel *c) {
    if (!c->deadline_ns) return -1;
    uint64_t now = sl_now_ns();
    return c->deadline_ns > now ? (int64_t)(c->deadline_ns - now) : 0;
}

/* A `Cancel` that's gone to another core can have runs on any of them, so its state is under one of a set of locks, as a channel's is. One that's stayed on its
 * thread never takes it. With one lock for them all, twelve cores each running work under a `Cancel` of their own took 18 times as long. */
#define CANCEL_LOCKS 64
static pthread_mutex_t cancel_locks[CANCEL_LOCKS] = {[0 ... CANCEL_LOCKS - 1] = PTHREAD_MUTEX_INITIALIZER};

static pthread_mutex_t *cancel_lock_of(SlCancel *c) { return &cancel_locks[sl_hash_int((uintptr_t)c) & (CANCEL_LOCKS - 1)]; }

static bool cancel_lock_take(SlCancel *c) {
    const bool shared = (c->h.flags & SL_SHARED) != 0;
    if (shared) pthread_mutex_lock(cancel_lock_of(c));
    return shared;
}

static void cancel_lock_give(SlCancel *c, bool taken) {
    if (taken) pthread_mutex_unlock(cancel_lock_of(c));
}

static void cancel_run_timer_gone(SleepToken *token) {
    token->run->timer = NULL;
}

static void cancel_interrupt(SlCancelRun *r) {
    r->fired = true;
    r->task->interrupted++;
    interrupt_task(r->task);
}

/* Each run is interrupted as leaving a scope interrupts a task. Every blocking operation already checks for that, so the work stops at the first one and unwinds
 * back to its run, and no further. A run on another thread is that thread's to interrupt, so the thread is told, and looks for the runs it has. */
static void cancel_fire(SlCancel *c, uint8_t why) {
    const bool shared = cancel_lock_take(c);
    if (c->state != SL_CANCEL_LIVE) {
        cancel_lock_give(c, shared);
        return;
    }
    c->state = why;
    Sched *others[MAX_WORKERS + 2];
    int other_count = 0;
    for (SlCancelRun *r = c->runs; r; r = r->next) {
        if (r->fired) continue;
        if (r->home == &sched) {
            cancel_interrupt(r);
            continue;
        }
        bool told = false;
        for (int i = 0; i < other_count; i++) told = told || others[i] == r->home;
        if (!told) others[other_count++] = r->home;
    }
    for (int i = 0; i < other_count; i++) {
        sl_retain(c);
        post(others[i], (Message){.kind = FIRE_CANCEL, .cancel = c});
    }
    cancel_lock_give(c, shared);
}

/* On the thread that was told. It may have started another run since, which hears about it just as if it had been there all along. */
static void cancel_deliver(SlCancel *c) {
    pthread_mutex_lock(cancel_lock_of(c));
    for (SlCancelRun *r = c->runs; r; r = r->next) {
        if (r->home == &sched && !r->fired) cancel_interrupt(r);
    }
    pthread_mutex_unlock(cancel_lock_of(c));
    sl_release(c);
}

void sl_cancel_cancel(SlCancel *c) { cancel_fire(c, SL_CANCEL_CANCELLED); }

uint8_t sl_cancel_state(SlCancel *c) {
    if (c->deadline_ns && sl_now_ns() >= c->deadline_ns) cancel_fire(c, SL_CANCEL_TIMED_OUT); /* which does nothing if it's already over */
    const bool shared = cancel_lock_take(c);
    const uint8_t state = c->state;
    cancel_lock_give(c, shared);
    return state;
}

uint8_t sl_cancel_run(SlCancel *c, SlClosure *f) {
    SlTask *t = current_task;
    SlCancelRun run = {.task = t, .home = &sched};
    if (c->deadline_ns && sl_now_ns() >= c->deadline_ns) cancel_fire(c, SL_CANCEL_TIMED_OUT);
    bool shared = cancel_lock_take(c);
    const uint8_t before = c->state;
    if (before != SL_CANCEL_LIVE) {
        cancel_lock_give(c, shared);
        return before;
    }
    run.next = c->runs;
    if (c->runs) c->runs->prev = &run;
    c->runs = &run;
    cancel_lock_give(c, shared);
    if (c->deadline_ns) {
        /* Each run has its own, on its own thread, so that whichever goes last doesn't have to reach into another's timers. */
        SleepToken *token = token_new();
        token->cancel = c;
        token->run = &run;
        run.timer = token;
        sched.sleepers++;
        timer_push((Timer){c->deadline_ns, token});
    }
    SL_CLOSURE_RUN(f);
    if (run.timer) {
        run.timer->cancel = NULL;
        run.timer->run = NULL;
        sched.sleepers--;
        timer_cancelled();
    }
    shared = cancel_lock_take(c);
    if (run.prev) {
        run.prev->next = run.next;
    } else {
        c->runs = run.next;
    }
    if (run.next) run.next->prev = run.prev;
    cancel_lock_give(c, shared);
    if (!run.fired) return SL_CANCEL_LIVE;
    t->interrupted--;
    /* Only what this run started stops here: a real cancel, a panic, or an outer run that fired too, all carry on. */
    if (sl_unwinding != SL_UNWIND_CANCEL || t->interrupted || t->cancelled) return SL_CANCEL_LIVE;
    sl_unwinding = SL_UNWIND_NONE;
    return c->state;
}

void sl_fd_watch_gone(int fd, SlCancel *c) {
    FdState *f = fd_state(fd);
    sl_retain(c);
    sl_release(f->gone);
    f->gone = c;
    if (f->hung_up) cancel_fire(c, SL_CANCEL_CANCELLED);
}

void sl_fd_unwatch_gone(int fd) {
    if (fd >= sched.fd_cap) return;
    SlCancel *c = sched.fds[fd].gone;
    sched.fds[fd].gone = NULL;
    sl_release(c);
}

SlObj *sl_task_locals(void) { return current_task->locals; }

int64_t sl_task_shown(int64_t by) { return current_task->shown += by; }

void sl_task_set_locals(SlObj *locals) {
    SlTask *t = current_task;
    SlObj *was = t->locals;
    t->locals = locals;
    sl_release(was);
}

/* Whether a task of `s` on this thread is waiting for its turn. */
static bool scope_has_runnable(SlScope *s) {
    for (SlTask *x = s->first; x; x = x->scope_next) {
        if (x->runnable) return true;
    }
    return false;
}

/* Until its tasks have finished, or the owner's timer, if it has one, has gone off. */
static void scope_wait(SlScope *s, bool timed) {
    SlTask *t = current_task;
    while (s->active > 0 && (!timed || t->sleep_token)) {
        SL_INVARIANT(s->owner == t && !t->runnable); /* the last task to finish wakes the owner, so anyone else waiting here would wait for good. And as wherever a task parks: one that's still queued from an earlier wake would come straight back */
        t->joining = s;
        t->wait = WAIT_JOIN;
        schedule(false);
        t->joining = NULL;
    }
}

void sl_scope_end(SlScope *s, bool early) {
    if (s->ended) return;
    s->left = true;
    if (SL_UNLIKELY(s->on_end != NULL) && scope_run_on_end(s)) early = true;
    SlTask *t = current_task;
    if (early || ((t->cancelled || t->interrupted) && t->shield == 0)) scope_cancel(s);
    scope_wait(s, false);
    SL_INVARIANT(s->active == 0 && !s->first && !s->remotes); /* the count and the lists agree that nothing's left: a task still on one would finish into a scope that's been freed */
    s->ended = true;
    if (s->interrupted_owner) t->interrupted--;
    SL_INVARIANT_SLOW(t->interrupted >= 0); /* below nothing reads as interrupted for good, and every wait after this would give up at once */
    if (s->panic) {
        unwind_with(s->panic);
        s->panic = NULL;
    }
    cancel_due();
}

int sl_scope_end_within(SlScope *s, bool early, int64_t ns, const char *fixture) {
    if (s->ended) return SL_SCOPE_ENDED;
    s->left = true;
    if (SL_UNLIKELY(s->on_end != NULL) && scope_run_on_end(s)) early = true;
    SlTask *t = current_task;
    int how = SL_SCOPE_ENDED;
    if (!early && !((t->cancelled || t->interrupted) && t->shield == 0) && s->active > 0) {
        /* Waits as `sl_scope_end` does, so the last task to finish wakes it at once, with the limit as a timer that wakes it too. Being cancelled or a task's
         * panic meanwhile cancels the tasks, as it would there, so they end. */
        timer_start(t, ns);
        scope_wait(s, true);
        timer_stop(t);
        /* A task whose own timer fell due with the limit is ready to run, and a tie goes to it. Each of those gets its turn, and a task that never stops
         * giving way still runs out of them. */
        for (int turns = 0; s->active > 0 && turns < 1000 && scope_has_runnable(s) && !sl_unwinding; turns++) sl_yield();
        if (s->active > 0) {
            if (can_write(STDOUT_FILENO)) fflush(stdout);
            const bool one = s->active == 1;
            fprintf(stderr, "the fixture %s's scope was still waiting for %lld task%s %g s after its tests, so %s cancelled\n", fixture, (long long)s->active,
                    one ? "" : "s", (double)ns / 1e9, one ? "it was" : "they were");
            how = SL_SCOPE_LATE;
            early = true;
        }
    }
    /* What `sl_scope_end` does next, up to where a task's panic comes out, so this can say whether one did, whenever it was. */
    if (early || ((t->cancelled || t->interrupted) && t->shield == 0)) scope_cancel(s);
    scope_wait(s, false);
    if (how == SL_SCOPE_ENDED && s->panic) how = SL_SCOPE_TASK_PANICKED;
    sl_scope_end(s, early);
    return how;
}

bool sl_task_interrupted(void) { return current_task->interrupted > 0; }

/* Called with the channel's lock held if it's shared. The lock is let go while waiting, and held again when this returns. It can have gone to another core while
 * this waited, and from then on it's shared for good, so this says whether it is now and holds the lock if so, for the caller to let go of. */
static bool chan_wait(SlChan *c, SlTask **head, SlTask **tail, bool sending) {
    SlTask *t = current_task;
    SL_INVARIANT_SLOW(!t->wait_chan && !t->parked_on); /* it's on no list yet: on two, whichever woke it second would be waking it out of something else */
    SL_INVARIANT(!t->runnable); /* as in `sl_sleep_ns` */
    t->wait = WAIT_CHAN;
    t->wait_chan = c;
    t->parked_on = c;
    t->home = &sched;
    t->wait_sending = sending;
    t->wait_next = NULL;
    t->wait_prev = *tail;
    if (*tail) {
        (*tail)->wait_next = t;
    } else {
        *head = t;
    }
    *tail = t;
    if (c->h.flags & SL_SHARED) {
        t->wait_counted = true;
        sched.shared_waiters++;
        chan_lock_give(c, true);
    } else {
        c->h.flags |= SL_WAITED_ON; /* so that if it's shared while this waits, `share_all` counts this */
    }
    schedule(false);
    SL_INVARIANT(!t->wait_chan); /* the other side: whoever woke it took it off the list first, or the list would go on pointing at a task that has moved on */
    t->parked_on = NULL;
    if (t->wait_counted) {
        t->wait_counted = false;
        sched.shared_waiters--;
    }
    if (chan_lock_take(c)) return true;
    if (!c->senders && !c->receivers) c->h.flags &= (uint16_t)~SL_WAITED_ON;
    return false;
}

/* Channels that have just been shared, which tasks of this thread were already waiting on. Those are counted from now, as tasks that wait on one from now are,
 * since another thread can wake them. Those woken already and not yet run aren't on its lists, and needn't be counted, as they're about to run. */
static __attribute__((noinline)) void chan_count_waiters(SlObj **items, size_t count) {
    for (size_t at = 0; at < count; at++) {
        SlChan *c = (SlChan *)items[at];
        if (!(c->h.flags & SL_WAITED_ON)) continue; /* which is left, as nothing looks at it once it's shared */
        for (int list = 0; list < 2; list++) {
            for (SlTask *x = list ? c->senders : c->receivers; x; x = x->wait_next) {
                x->wait_counted = true;
                sched.shared_waiters++;
            }
        }
    }
}

static void wake_one(SlTask **head, SlTask **tail) {
    SlTask *t = *head;
    if (!t) return;
    SL_INVARIANT(t->wait_chan); /* whoever's on a list still says it's waiting on a channel, or it left without being taken off */
    SL_INVARIANT_SLOW(!t->wait_prev);
    *head = t->wait_next;
    if (*head) {
        (*head)->wait_prev = NULL;
    } else {
        *tail = NULL;
    }
    t->wait_chan = NULL;
    /* A thread never touches another's tasks, so it's told. */
    if (t->home == &sched) {
        make_runnable(t);
    } else {
        post(t->home, (Message){.kind = WAKE_TASK, .task = t});
    }
}

SlChan *sl_chan_new(int64_t capacity, int64_t item_size, void (*drop)(SlObj *)) {
    int64_t bytes = 0;
    char *items = NULL;
    if (capacity < 1) {
        sl_panic_soft(sl_where, "a channel's capacity has to be at least 1");
    } else if (__builtin_mul_overflow(capacity, item_size, &bytes) || !(items = malloc((size_t)bytes))) {
        sl_panic_soft(sl_where, "that's too many items for a channel to hold");
    }
    /* It's about to be released by whoever's unwinding, but it has to be a real channel until then. */
    if (!items) {
        capacity = 1;
        items = malloc((size_t)item_size);
        if (!items) abort();
    }
    SlChan *c = sl_alloc(sizeof(SlChan), drop);
    c->capacity = capacity;
    c->item_size = item_size;
    c->items = items;
    return c;
}

/* Gives the receiver that has waited longest an item nobody's been promised, if there's one of each. It's taken off the list now and runs later, and the
   item is its own until then. */
static void chan_promise(SlChan *c) {
    SlTask *t = c->receivers;
    if (!t || c->count == c->promised) return;
    c->promised++;
    t->chan_promised = true;
    wake_one(&c->receivers, &c->receivers_tail);
}

/* Whether a receiver has to wait: nothing's there for it, counting out what others were promised. */
static bool chan_nothing_for(const SlChan *c, const SlTask *t) { return !t->chan_promised && c->count == c->promised; }

static void chan_put(SlChan *c, const void *item) {
    SL_INVARIANT((uint64_t)c->count < (uint64_t)c->capacity); /* there's room, or this goes over an item nobody has taken yet */
    SL_INVARIANT_SLOW((uint64_t)c->head < (uint64_t)c->capacity);
    memcpy(c->items + (c->head + c->count) % c->capacity * c->item_size, item, (size_t)c->item_size);
    c->count++;
    chan_promise(c);
}

static bool chan_send_locked(SlChan *c, const void *item, bool *shared) {
    while (c->count == c->capacity && !c->closed && !cancel_due()) *shared = chan_wait(c, &c->senders, &c->senders_tail, true);
    if (c->closed) return false;
    if (cancel_due()) {
        /* It may have been woken for this room, and someone else is still waiting for it. */
        if (c->count < c->capacity) wake_one(&c->senders, &c->senders_tail);
        return false;
    }
    chan_put(c, item);
    return true;
}

bool sl_chan_send(SlChan *c, const void *item) {
    bool shared = chan_lock_take(c);
    const bool sent = chan_send_locked(c, item, &shared);
    chan_lock_give(c, shared);
    return sent;
}

bool sl_chan_try_send(SlChan *c, const void *item) {
    const bool shared = chan_lock_take(c);
    /* It doesn't wait, so sl_hold_still has nothing against it. */
    const bool sent = !(c->closed || c->count == c->capacity || (!current_task->held && cancel_due()));
    if (sent) chan_put(c, item);
    chan_lock_give(c, shared);
    return sent;
}

bool sl_chan_pop(SlChan *c, void *item) {
    if (c->count == 0) {
        SL_INVARIANT(!c->senders && !c->receivers); /* it's being freed, and a task waiting on it would be left on the lists of a channel that's gone */
        free(c->items);
        c->items = NULL;
        return false;
    }
    memcpy(item, c->items + c->head * c->item_size, (size_t)c->item_size);
    c->head = (c->head + 1) % c->capacity;
    c->count--;
    return true;
}

static bool chan_take(SlChan *c, void *item) {
    SlTask *t = current_task;
    const bool promised = t->chan_promised;
    if (promised) {
        t->chan_promised = false;
        c->promised--;
        SL_INVARIANT(c->promised >= 0 && c->count > c->promised); /* what it was promised is still there */
    }
    if (cancel_due()) {
        /* It may have been woken for this item, and someone else is still waiting for it. */
        chan_promise(c);
        return false;
    }
    if (c->count == c->promised) return false;
    SL_INVARIANT((uint64_t)c->head < (uint64_t)c->capacity); /* or what's read as an item is from outside the buffer */
    SL_INVARIANT_SLOW((uint64_t)c->count <= (uint64_t)c->capacity); /* what `chan_put` saw going in, coming out */
    /* The oldest items are the ones promised, to tasks that waited before this one asked. One of those takes the oldest. Anything else takes the first after
       them, and they move up over where it was. There's rarely more than one of them: a promised task takes its own the next time it runs. */
    const int64_t after = promised ? 0 : c->promised;
    memcpy(item, c->items + (c->head + after) % c->capacity * c->item_size, (size_t)c->item_size);
    for (int64_t i = after; i > 0; i--) {
        memcpy(c->items + (c->head + i) % c->capacity * c->item_size, c->items + (c->head + i - 1) % c->capacity * c->item_size, (size_t)c->item_size);
    }
    c->head = (c->head + 1) % c->capacity;
    c->count--;
    wake_one(&c->senders, &c->senders_tail);
    return true;
}

bool sl_chan_recv(SlChan *c, void *item) {
    bool shared = chan_lock_take(c);
    while (chan_nothing_for(c, current_task) && !c->closed && !cancel_due()) shared = chan_wait(c, &c->receivers, &c->receivers_tail, false);
    const bool got = chan_take(c, item);
    chan_lock_give(c, shared);
    return got;
}

bool sl_chan_recv_within(SlChan *c, void *item, int64_t ns) {
    SlTask *t = current_task;
    bool shared = chan_lock_take(c);
    if (ns > 0 && chan_nothing_for(c, t) && !c->closed && !cancel_due()) {
        timer_start(t, ns);
        while (chan_nothing_for(c, t) && !c->closed && !cancel_due() && t->sleep_token) shared = chan_wait(c, &c->receivers, &c->receivers_tail, false);
        timer_stop(t);
    }
    const bool got = chan_take(c, item);
    chan_lock_give(c, shared);
    return got;
}

bool sl_chan_is_closed(SlChan *c) {
    const bool shared = chan_lock_take(c);
    const bool closed = c->closed;
    chan_lock_give(c, shared);
    return closed;
}

void sl_chan_close(SlChan *c) {
    const bool shared = chan_lock_take(c);
    c->closed = true;
    while (c->receivers) wake_one(&c->receivers, &c->receivers_tail);
    while (c->senders) wake_one(&c->senders, &c->senders_tail);
    chan_lock_give(c, shared);
}

void sl_yield(void) {
    if (cancel_due()) return;
    make_runnable(current_task);
    schedule(false);
    cancel_due();
}

void sl_sleep_ns(int64_t ns) {
    if (cancel_due()) return;
    if (ns <= 0) {
        sl_yield();
        return;
    }
    SlTask *t = current_task;
    timer_start(t, ns);
    t->wait = WAIT_SLEEP;
    SL_INVARIANT(!t->runnable); /* one that parks while it's still queued from an earlier wake comes straight back, with whatever it was waiting for still able to wake it out of something else */
    schedule(false);
    cancel_due();
}

/* For a frame loop on this thread, such as Gooey's. Whatever can run does, for FRAME_TASKS_NS at most. The loop learns whether anything ran,
 * how long until a timer is due, and the reactor's descriptor. That's readable while something on it is ready, so a thread of the loop's own
 * can watch it while the loop waits for input. A replay's clock is its frames while tasks run in real time, so it asks for `wait_ms` first,
 * which is only waited if a task is waiting on something. -1 means this task is unwinding.
 *
 * In a replay, what's on the blocking pool is file system work, which takes almost no time and can't say how far it's got. So it's waited
 * for, and so is what the tasks it wakes do next, as when Gooey waits for a directory it's listing. That makes a picture of what a task
 * found on disk exact. */
static int frame_tasks(int64_t wait_ms, int64_t *due_ms, int *reactor_fd) {
    reactor_init();
    /* The watchdog is only woken for a task to run. Gooey's loop comes round once a second with nothing to do, and waking it then would keep it
     * awake for a second of checks each time, so a window with tasks waiting on a socket would never be idle. */
    atomic_store(&sched.waiting, false);
    *reactor_fd = sched.reactor_fd;
    if (wait_ms > 0 && !sched.run_head && (sched.fd_waiters > 0 || sched.pool_pending > 0 || sched.sleepers > 0)) {
        reactor_wait((int)wait_ms);
        deliver_stop();
    }
    poll_reactor(false);
    if (sched.run_head) watch_waiting(false);
    bool ran = false;
    for (;;) {
        const uint64_t until = sl_now_ns() + FRAME_TASKS_NS;
        while (sched.run_head && !sl_unwinding && sl_now_ns() < until) {
            ran = true;
            sl_yield();
        }
        if (wait_ms <= 0 || sl_unwinding || sched.pool_pending == 0) break;
        if (!sched.run_head) reactor_wait(100);
        poll_reactor(false);
    }
    watch_waiting(true); /* until the frame loop asks again: it waits for input, and draws, on its own */
    if (sl_unwinding) return -1;
    const uint64_t now = sl_now_ns();
    uint64_t at = sched.run_head ? now : sched.timer_count > 0 ? sched.timers[0].deadline : 0;
    if (sched.deadlines && (at == 0 || sched.next_sweep < at)) at = sched.next_sweep;
    *due_ms = at == 0 ? -1 : at > now ? (int64_t)((at - now) / 1000000 + 1) : 0;
    const int64_t pool_ms = sched.pool_pending > 0 ? pool_look() : -1;
    if (pool_ms >= 0 && (*due_ms < 0 || pool_ms < *due_ms)) *due_ms = pool_ms;
    return ran;
}

int64_t sl_program_stop_signal(void) { return stop_asked; }

bool sl_program_stopping(void) {
    watch_for_stop();
    return stop_asked || stop_said;
}

/* A negative `ns` waits with no limit. */
bool sl_program_wait_for_stop(int64_t ns) {
    watch_for_stop();
    if (sl_worker_thread) {
        /* What's told about a stop is the first thread's list of waiters, so a task on another core has to look. */
        const uint64_t until = ns < 0 ? UINT64_MAX : sl_now_ns() + (uint64_t)ns;
        enum { LOOK_EVERY_NS = 20000000 };
        while (!stop_asked && !stop_said && !cancel_due() && sl_now_ns() < until) {
            const uint64_t left = until - sl_now_ns();
            sl_sleep_ns(left < LOOK_EVERY_NS ? (int64_t)left : LOOK_EVERY_NS);
        }
        return stop_asked || stop_said;
    }
    SlTask *t = current_task;
    if (ns > 0 && !stop_asked && !stop_said && !cancel_due()) timer_start(t, ns);
    while (!stop_asked && !stop_said && !cancel_due() && (ns < 0 || t->sleep_token)) chan_wait(&stop_waiters, &stop_waiters.receivers, &stop_waiters.receivers_tail, false);
    timer_stop(t);
    return stop_asked || stop_said;
}

void sl_program_stop(void) {
    stop_said = true;
    deliver_stop();
    if (sl_worker_thread && stop_can_wake) reactor_wake(stop_sched);
}

void sl_program_stop_release(void) { stop_said = false; }

static uint64_t next_epoch(void) {
    static _Atomic uint64_t epochs;
    return atomic_fetch_add_explicit(&epochs, 1, memory_order_relaxed) + 1;
}

void sl_fd_register(int fd) {
#ifdef SL_SIM
    if (sim.on) {
        if (!sim_made(fd)) die("a simulated test can only wait on a socket of its own, and not on a pipe, another process or a descriptor it was handed: make it a `test` without `sim`");
        sim.sockets = true;
    }
#endif
    reactor_init();
    SL_INVARIANT(fd < 0 || fd >= sched.fd_cap || (!sched.fds[fd].reader && !sched.fds[fd].writer)); /* the number is new, so whoever this says is waiting on it was waiting on one that was closed under them */
    *fd_state(fd) = (FdState){.registered = true, .epoch = next_epoch()};
    if (!reactor_add(fd)) die("can't add a descriptor to the reactor");
}

void sl_fd_join(int fd, bool here) {
    if (here) {
        fd_state(fd)->shared = true;
        return;
    }
    reactor_init();
    SL_INVARIANT(fd < 0 || fd >= sched.fd_cap || (!sched.fds[fd].reader && !sched.fds[fd].writer)); /* as in `sl_fd_register` */
    *fd_state(fd) = (FdState){.registered = true, .shared = true, .epoch = next_epoch()};
    if (!reactor_add(fd)) die("can't add a descriptor to the reactor");
}

int sl_forks;

void *sl_fd_thread(void) { return &sched; }

uint64_t sl_fd_epoch(int fd) { return fd >= 0 && fd < sched.fd_cap ? sched.fds[fd].epoch : 0; }

/* On the thread whose descriptors these are. Whoever is parked returns from `sl_fd_wait` as if the descriptor were ready, and looks again. A wake that took a while
 * to get here, from another thread, can find the number closed and registered again for something else, which a different epoch says, and then it wakes nobody. */
static void fd_wake_parked(int fd, bool write, uint64_t epoch) {
    if (fd < 0 || fd >= sched.fd_cap || !epoch || sched.fds[fd].epoch != epoch) return;
    SlTask *t = write ? sched.fds[fd].writer : sched.fds[fd].reader;
    if (t) fd_wake(t);
}

void sl_fd_wake(void *thread, int fd, bool write, uint64_t epoch) {
    if (thread == &sched) {
        fd_wake_parked(fd, write, epoch);
    } else {
        post(thread, (Message){.kind = WAKE_FD, .fd = fd, .write = write, .epoch = epoch});
    }
}

typedef struct StdinRead {
    char *into;
    size_t room;
    ssize_t got;
    int error;
} StdinRead;

static void stdin_read_job(void *arg) {
    StdinRead *r = arg;
    r->got = read(STDIN_FILENO, r->into, r->room);
    r->error = errno;
}

/* A read of stdin, or -2 if the task was stopped first. A pipe or a terminal waits on the reactor, which only says when something changes, so it looks first.
 * A file, or whatever else the reactor won't take, is read on the pool, as `fs` reads, unless the kernel has what's next in memory. stdin isn't marked as
 * registered, as it's not this program's to close after a fork. */
static uint8_t stdin_how(void) {
    static _Thread_local uint8_t how; /* 1 once it's on this thread's reactor, 2 if that wouldn't take it */
    if (!how) {
        reactor_init();
        how = reactor_add(STDIN_FILENO) ? 1 : 2;
        if (how == 1) *fd_state(STDIN_FILENO) = (FdState){0};
    }
    return how;
}

/* A file is always ready, and is read on the pool. */
int sl_stdin_wait(int64_t ns) {
    if (stdin_how() != 1) return cancel_due() ? -2 : 0;
    const uint64_t deadline = sl_deadline_ns(ns);
    for (;;) {
        struct pollfd in = {.fd = STDIN_FILENO, .events = POLLIN};
        if (poll(&in, 1, 0) != 0) return 0;
        const SlFdWait waited = sl_fd_wait(STDIN_FILENO, false, deadline);
        if (waited == SL_FD_CANCELLED) return -2;
        if (waited == SL_FD_TIMEOUT) return 1;
    }
}

int64_t sl_stdin_read(char *into, size_t room) {
    if (stdin_how() == 1) {
        for (;;) {
            struct pollfd in = {.fd = STDIN_FILENO, .events = POLLIN};
            if (poll(&in, 1, 0) != 0) return read(STDIN_FILENO, into, room);
            if (sl_fd_wait(STDIN_FILENO, false, 0) == SL_FD_CANCELLED) return -2;
        }
    }
    /* As `fs` does: this is also where a task that reads one piece after another gives the others their turn. */
    bool pool = false;
    sl_blocking_fs(NULL, &pool);
    if (cancel_due()) return -2;
    if (!pool) return read(STDIN_FILENO, into, room);
#if defined(__linux__) && defined(SYS_preadv2)
    struct iovec to = {into, room < 262144 ? room : 262144};
    const ssize_t got = syscall(SYS_preadv2, STDIN_FILENO, &to, 1, -1L, 0L, 0x8 /* RWF_NOWAIT, at the file's own offset */);
    if (got >= 0) return got;
#endif
    StdinRead r = {into, room, 0, 0};
    sl_blocking(stdin_read_job, &r);
    errno = r.error;
    return r.got;
}

void sl_fd_forget(int fd) {
    /* Closing it removes it from the reactor, unless it's been duplicated, which nothing here does. */
    if (fd >= sched.fd_cap) return;
    /* A task still parked on it would never hear from the reactor again, and when it's cancelled it would clear whoever has the number by then. */
    SL_INVARIANT(fd >= 0 && !sched.fds[fd].reader && !sched.fds[fd].writer);
    sl_release(sched.fds[fd].gone);
    sched.fds[fd] = (FdState){0};
}

SlFdWait sl_fd_wait(int fd, bool write, uint64_t deadline_ns) {
    if (cancel_due()) return SL_FD_CANCELLED;
    SlTask *t = current_task;
    FdState *f = fd_state(fd);
    bool *ready = write ? &f->write_ready : &f->read_ready;
    if (*ready || (!write && f->hung_up)) {
        *ready = false;
        return SL_FD_READY;
    }
    SL_INVARIANT(!(write ? f->writer : f->reader) && !t->fd_deadline && !t->runnable); /* one task a side: a second would take the first's place, and nothing would ever wake the first */
    if (write) {
        f->writer = t;
    } else {
        f->reader = t;
    }
    t->wait = WAIT_FD;
    t->wait_fd = fd;
    t->wait_write = write;
    t->timed_out = false;
    sched.fd_waiters++;
    if (deadline_ns) {
        t->fd_deadline = deadline_ns;
        deadline_add(t);
    }
    schedule(false);
    if (cancel_due()) return SL_FD_CANCELLED;
    if (t->timed_out) return SL_FD_TIMEOUT;
    f = fd_state(fd); /* the table may have moved */
    if (write) {
        f->write_ready = false;
    } else {
        f->read_ready = false;
    }
    return SL_FD_READY;
}

/* `sl_fd_io_hook`'s, for what `fs` opens that isn't a file, such as a FIFO or a terminal. Its descriptor doesn't wait, and this task parks on the reactor
 * until it's ready, so nothing holds a thread of the pool, as a read made there could for good. The descriptor is registered the first time it has to
 * wait, and forgotten when `bytes` is NULL. With `len` 0, it's waited on once and nothing's read. One the reactor won't take, as in a simulated test or as
 * WebAssembly, is waited for in place. */
static int64_t fd_io(int fd, void *bytes, size_t len, bool writing) {
    if (!bytes) {
        if (fd < sched.fd_cap && sched.fds[fd].registered) sl_fd_forget(fd);
        return 0;
    }
    for (bool waited = false;; waited = true) {
        if (len == 0 && waited) return 0;
        const ssize_t n = len == 0 ? -1 : writing ? write(fd, bytes, len) : read(fd, bytes, len);
        if (len == 0) errno = EAGAIN; /* only to wait */
        if (n >= 0) return n;
        if (errno == EINTR) continue;
        if (errno != EAGAIN && errno != EWOULDBLOCK) return -1;
        bool watched = fd < sched.fd_cap && sched.fds[fd].registered;
#ifdef SL_SIM
        if (sim.on) watched = false;
        else
#endif
        if (!watched) {
            reactor_init();
            *fd_state(fd) = (FdState){.registered = true, .epoch = next_epoch()};
            watched = reactor_add(fd);
            if (!watched) *fd_state(fd) = (FdState){0};
        }
        if (!watched) {
            struct pollfd one = {.fd = fd, .events = writing ? POLLOUT : POLLIN};
            (void)poll(&one, 1, -1);
            continue;
        }
        if (sl_fd_wait(fd, writing, 0) == SL_FD_CANCELLED) {
            errno = ECANCELED;
            return -1;
        }
    }
}

extern int64_t (*sl_fd_io_hook)(int fd, void *bytes, size_t len, bool write);
__attribute__((constructor)) static void fs_waits_here(void) { sl_fd_io_hook = fd_io; }

/* The new process has only the task that forked, so everything the others were waiting on or holding goes. They're never resumed, so nothing
 * of theirs is freed and no `defer` of theirs runs, which is why this process has to end with `_exit`. Their descriptors are closed, or the
 * other side of a connection would never hear that it was over. A pool thread doesn't survive a fork, and may have held the lock when it happened. */
static void workers_forget(void);

void sl_tasks_after_fork(void) {
    sl_forks++;
    for (int fd = 0; fd < sched.fd_cap; fd++) {
        if (sched.fds[fd].registered && !sched.fds[fd].shared) close(fd);
        sched.fds[fd] = (FdState){0};
    }
    sched.run_head = sched.run_tail = NULL;
    sched.finished = NULL;
    sched.timer_count = sched.cancelled_timers = sched.sleepers = 0;
    sched.fd_waiters = 0;
    sched.deadlines = NULL;
    if (sched.reactor_ready) close(sched.reactor_fd);
    sched.reactor_ready = false;
#ifndef SL_USE_KQUEUE
    if (sched.wake_ready) close(sched.wake_fd);
#endif
    stop_can_wake = 0;
    stop_waiters.receivers = stop_waiters.receivers_tail = NULL;
    sched.wake_ready = pool.started = false;
    pool.head = pool.tail = NULL;
    pool.queued = pool.idle = pool.threads = pool.starting = 0;
    atomic_store(&sched.done, NULL);
    atomic_store(&sched.inbox, NULL);
    atomic_store(&sched.wake_pending, false);
    sched.pool_pending = 0;
    pthread_mutex_init(&pool.mutex, NULL);
    pthread_cond_init(&pool.wake, NULL);
    /* The watchdog didn't come along either, and the other threads it watched aren't here. */
    pthread_mutex_init(&watch.lock, NULL);
    pthread_cond_init(&watch.wake, NULL);
    watch.started = sched.watched = false;
    watch.count = watch.workers = 0;
    watch.asleep = false;
    /* Nor did the threads for other cores, so the next work for one starts them again. */
    workers_forget();
}

static void pool_catch_up(uint64_t now);

static void *pool_thread(void *unused) {
    (void)unused;
    pthread_mutex_lock(&pool.mutex);
    pool.starting--;
    for (;;) {
        pool.idle++;
        if (pool.head) pool_catch_up(coarse_now()); /* a burst of slow jobs, with nothing added after it, is seen here */
        while (!pool.head) pthread_cond_wait(&pool.wake, &pool.mutex);
        pool.idle--;
        pool.queued--;
        PoolJob *job = pool.head;
        pool.head = job->next;
        if (!pool.head) pool.tail = NULL;
        pthread_mutex_unlock(&pool.mutex);

        job->fn(job->arg);
        if (job->task) {
            done_push(job->home, job);
        } else {
            free(job);
        }
        pthread_mutex_lock(&pool.mutex);
    }
    return NULL;
}

/* Under the pool's lock. Past the first few, a thread that can't be started leaves the jobs to the ones there are, and no more are tried. */
static void pool_grow(int to) {
#ifdef SL_WASM
    (void)to;
    die("WebAssembly has no threads for the blocking pool");
#else
    /* Signals belong to the scheduler thread, which has the alternate stack. */
    sigset_t all, previous;
    sigfillset(&all);
    pthread_sigmask(SIG_SETMASK, &all, &previous);
    while (pool.threads < to) {
        pthread_t thread;
        if (pthread_create(&thread, NULL, pool_thread, NULL) != 0) {
            if (pool.threads < POOL_THREADS) die("can't start the blocking pool");
            pool.most = pool.threads;
            break;
        }
        pthread_detach(thread);
        pool.threads++;
        pool.starting++;
    }
    pthread_sigmask(SIG_SETMASK, &previous, NULL);
#endif
}

static void pool_start(void) {
    wake_listen();
    const int cpus = (int)sl_usable_cpus();
    pthread_mutex_lock(&pool.mutex);
    if (!pool.started) {
        pool.started = true;
        pool.most = cpus > POOL_THREADS ? cpus : POOL_THREADS;
        pool_grow(POOL_THREADS);
    }
    pthread_mutex_unlock(&pool.mutex);
}

/* Under the pool's lock, when a job's added, when a thread's done with one, and from `pool_look` in between. A thread that's been told of a job is still counted
 * as waiting until it takes one, so more jobs than threads waiting means some have to wait. The pool grows only once the oldest of those has waited a while, which
 * is when its threads are held by something slow, and not while they're getting through many quick jobs: 64 tasks listing one directory took 1.4 s on 4 threads
 * and 2.0 s when the pool grew whenever all 4 were busy, as the kernel has them take turns on it. No more threads than CPUs, as the pool also runs work that keeps
 * a core busy, such as hashing a password in 19 MiB. */
static void pool_catch_up(uint64_t now) {
    const int short_of = pool.queued - pool.idle - pool.starting;
    if (short_of > 0 && pool.threads < pool.most && now - pool.head->queued_at >= POOL_WAITED_NS) {
        pool_grow(pool.threads + short_of < pool.most ? pool.threads + short_of : pool.most);
    }
}

/* For a scheduler with something on the pool. When all the threads are held by something slow, one more job has nothing after it that would have the pool grow, so
 * this does once it's waited long enough. Gives how long until then, in ms, or -1 with nothing to come back for. */
static int64_t pool_look(void) {
    int64_t again = -1;
    pthread_mutex_lock(&pool.mutex);
    if (pool.head) {
        const uint64_t now = coarse_now();
        pool_catch_up(now);
        const uint64_t waited = now - pool.head->queued_at;
        if (waited < POOL_WAITED_NS && pool.queued > pool.idle + pool.starting && pool.threads < pool.most) again = (int64_t)((POOL_WAITED_NS - waited) / 1000000 + 1);
    }
    pthread_mutex_unlock(&pool.mutex);
    return again;
}

static void pool_add(PoolJob *job) {
    job->queued_at = coarse_now();
    pthread_mutex_lock(&pool.mutex);
    if (pool.tail) {
        pool.tail->next = job;
    } else {
        pool.head = job;
    }
    pool.tail = job;
    pool.queued++;
    pool_catch_up(job->queued_at);
    pthread_cond_signal(&pool.wake);
    pthread_mutex_unlock(&pool.mutex);
}

/* Runs a blocking C function on the pool and parks this task until it's done. It can't be interrupted once started, since the job and what it reads and writes are
 * on this task's stack, so a cancel takes effect once it's back. It mustn't touch Sloppy objects, whose counts aren't atomic. */
static void pool_park(void (*fn)(void *), void *arg) {
    pool_start();
    SlTask *t = current_task;
    /* On this stack, which stays put while the task is parked. */
    PoolJob job = {fn, arg, t, &sched, NULL};
    SL_INVARIANT(!t->runnable); /* as in `sl_sleep_ns`, and here what it would come back to is a job that a pool thread still has */
    t->wait = WAIT_BLOCKING;
    sched.pool_pending++;
    pool_add(&job);
    schedule(false);
    SL_INVARIANT(!job.task); /* woken by anything but the job coming back, this would return with a pool thread still reading and writing what's on this stack */
}

void sl_blocking(void (*fn)(void *), void *arg) {
#ifdef SL_WASM
    /* With no other thread to make it, it's made here and holds everything up, and the others get their turn after, as in a simulated test. */
    fn(arg);
    sl_yield();
    return;
#endif
#ifdef SL_SIM
    if (sim.on) { /* made here, as which of two calls on the pool ended first would be the system's to say, and then others get their turn as they would have */
        fn(arg);
        sl_yield();
        return;
    }
#endif
    pool_park(fn, arg);
    cancel_due();
}

/* Whether nothing else on this thread could be waiting for it to come back, so a call that blocks holds up no one. A worker is never alone, as what
 * it's given comes from other threads. */
static bool alone(void) {
    return !sched.run_head && sched.sleepers == 0 && sched.fd_waiters == 0 && sched.pool_pending == 0 && sched.shared_waiters == 0 && !sl_worker_thread;
}

/* A C function marked `blocking`. Made here when it would hold up no one, and inside an `Atom`'s `update`, where giving way is a panic and C holds
 * everything up as it always has. Otherwise on the pool. Being cancelled meanwhile is left for the task's next wait to notice, as what came back may be
 * something the program has to close. */
void sl_blocking_extern(void (*fn)(void *), void *arg) { SL_BLOCKING_EXTERN(fn, arg) /* tasks.c's own, at its end, for a program where C can ask */
#ifdef SL_WASM
    fn(arg);
    return;
#endif
#ifdef SL_SIM
    if (sim.on) {
        fn(arg);
        return;
    }
#endif
    if (alone() || current_task->held > 0) {
        fn(arg);
        return;
    }
    pool_park(fn, arg);
}

/* A file system call is quick and needs little stack, so when nothing on this thread could be held up by it, it's cheaper to make it here than to hand it across. */
void sl_blocking_fs(void (*fn)(void *), void *arg) {
#ifdef SL_SIM
    if (sim.on) {
        /* Never tried where it is: whether the kernel had a file in memory would decide who runs next. Otherwise as any call on the pool is in one. */
        if (fn) sl_blocking(fn, arg);
        else *(bool *)arg = false;
        return;
    }
#endif
    const bool here = alone() && current_task->held == 0;
    if (!fn) {
        /* A call made here without the pool is still somewhere a cancelled task stops. On the pool it also let every other task run, each time, so a task
         * that reads one file after another mustn't now keep them waiting: it gives way every few calls (some tens of microseconds) while another can run,
         * and when the reactor's due a look. Not where giving way is a panic; the pool is left to say that. */
        bool *answer = arg;
        *answer = !here && current_task->held == 0;
        if (!*answer) return;
        if ((sched.run_head && ++sched.fs_here % 8 == 0) || poll_due()) sl_yield();
        else cancel_due();
        return;
    }
    if (here) {
        fn(arg);
        return;
    }
    sl_blocking(fn, arg);
}

typedef struct SendFile {
    int fd, file;
    int64_t at;
    size_t len;
    int64_t sent;
    int error;
} SendFile;

static void send_file_now(void *arg) {
    SendFile *s = arg;
#ifdef SL_SIM
    s->sent = sl_io_sendfile(s->fd, s->file, &s->at, s->len);
#elif defined(__linux__)
    off_t at = (off_t)s->at;
    s->sent = sl_io_sendfile(s->fd, s->file, &at, s->len);
    s->at = (int64_t)at;
#else
    errno = ENOSYS;
    s->sent = -1;
#endif
    s->error = s->sent < 0 ? errno : 0;
}

#if defined(__linux__) && !defined(SL_SIM)
#ifndef SYS_cachestat
#define SYS_cachestat 451 /* Linux 6.5's, the same number on every architecture */
#endif
/* Whether every page of that much of the file is in memory, so sending it won't wait for the disk. Without the call, which came in Linux 6.5 and which a sandbox can
 * refuse, it can't be known, and once that's found the answer is no, so every run goes to the pool. Asking takes about 5 µs for 1 MiB here, and the pool about 7.
 * mincore on a mapping of it, the other way to ask, took 12 µs, more than the pool, and so isn't used. */
static bool file_in_memory(int file, int64_t at, size_t len) {
    static _Thread_local bool missing; /* each thread finds out for itself, as that costs one call */
    if (missing || len == 0) return !missing;
    struct {
        uint64_t off, len;
    } range = {(uint64_t)at, len};
    struct {
        uint64_t nr_cache, nr_dirty, nr_writeback, nr_evicted, nr_recently_evicted;
    } found;
    if (syscall(SYS_cachestat, file, &range, &found, 0) != 0) {
        if (errno == ENOSYS || errno == EPERM) missing = true;
        return false;
    }
    const uint64_t page = (uint64_t)sysconf(_SC_PAGESIZE);
    return found.nr_cache >= ((uint64_t)at + len + page - 1) / page - (uint64_t)at / page;
}
#endif

int64_t sl_send_file(int fd, int file, int64_t *at, size_t len) {
    SendFile s = {fd, file, *at, len, 0, 0};
    bool pool = false;
    sl_blocking_fs(NULL, &pool);
#if defined(__linux__) && !defined(SL_SIM)
    if (pool && !file_in_memory(file, *at, len)) {
        /* The pool's threads have every signal blocked, so SIGPIPE can't reach the program from there either. */
        sl_blocking(send_file_now, &s);
    } else {
        /* SIGPIPE goes to the thread that raised it, so blocked here it waits, and is taken back before it's unblocked. One that was waiting already is
         * someone else's, and stays. The kernel raises it even when it then says how much went before the connection broke, so it's looked for after
         * anything short of all of it, and not only after EPIPE. */
        sigset_t pipe, before, waiting;
        sigemptyset(&pipe);
        sigaddset(&pipe, SIGPIPE);
        pthread_sigmask(SIG_BLOCK, &pipe, &before);
        const bool was_waiting = sigpending(&waiting) == 0 && sigismember(&waiting, SIGPIPE);
        send_file_now(&s);
        if (!was_waiting && s.sent != (int64_t)len && sigpending(&waiting) == 0 && sigismember(&waiting, SIGPIPE)) {
            const struct timespec now = {0, 0};
            while (sigtimedwait(&pipe, NULL, &now) < 0 && errno == EINTR) {}
        }
        pthread_sigmask(SIG_SETMASK, &before, NULL);
    }
#else
    (void)pool;
    send_file_now(&s);
#endif
    *at = s.at;
    errno = s.error;
    return s.sent;
}

void sl_blocking_detached(void (*fn)(void *), void *arg) {
#ifdef SL_WASM
    fn(arg);
    return;
#endif
    pool_start();
    PoolJob *job = malloc(sizeof *job);
    if (!job) abort();
    *job = (PoolJob){fn, arg, NULL, NULL, NULL};
    pool_add(job);
}

/* `sl_blocking_until`'s job, which the job and the task that's waiting share by a count, as whichever is last frees it. The job only touches its own end of a
 * pipe, so nothing about a task that's gone can go wrong. */
typedef struct Leavable {
    void (*run)(void *), (*drop)(void *);
    void *arg;
    int tell;
    int refs;
} Leavable;

static void leavable_release(Leavable *d) {
    if (__atomic_sub_fetch(&d->refs, 1, __ATOMIC_ACQ_REL) != 0) return;
    if (d->drop) d->drop(d->arg);
    free(d);
}

static void leavable_job(void *job) {
    Leavable *d = job;
    d->run(d->arg);
    /* If nobody's reading any more, that's an error nobody needs to hear about. The pool's threads have every signal blocked, so it can't be SIGPIPE either. */
    (void)!write(d->tell, "", 1);
    close(d->tell);
    leavable_release(d);
}

SlFdWait sl_blocking_until(void (*run)(void *), void (*drop)(void *), void *arg, uint64_t deadline, bool *failed) {
    *failed = false;
    int ends[2];
    Leavable *d = malloc(sizeof *d);
    if (!d || pipe(ends) != 0) {
        free(d);
        *failed = true;
        return SL_FD_READY;
    }
    fcntl(ends[0], F_SETFD, FD_CLOEXEC);
    fcntl(ends[0], F_SETFL, fcntl(ends[0], F_GETFL) | O_NONBLOCK);
    fcntl(ends[1], F_SETFD, FD_CLOEXEC);
    *d = (Leavable){run, drop, arg, ends[1], 2};
    sl_fd_register(ends[0]);
    sl_blocking_detached(leavable_job, d);
    SlFdWait waited;
    char told;
    for (;;) {
        if (read(ends[0], &told, 1) >= 0) {
            waited = SL_FD_READY;
            break;
        }
        waited = sl_fd_wait(ends[0], false, deadline);
        if (waited != SL_FD_READY) break;
    }
    sl_fd_forget(ends[0]);
    close(ends[0]);
    if (waited == SL_FD_READY) d->drop = NULL; /* it's finished with `arg`, which is the caller's again */
    leavable_release(d);
    return waited;
}

/* The watchdog: a thread that notices when a scheduler hasn't come back to choose what runs next for longer than SLOPPY_WATCHDOG_MS (1000 by default, or `off`)
 * while something else on that thread is waiting to run. It says so on stderr once, and again when the scheduler is back. Otherwise a task that never parks is
 * silent: it holds up every other task on its thread, including a server's other requests and a job's heartbeats, and nothing says why.
 *
 * A scheduler pays for it with a count it adds to each time it chooses (a plain store), a pointer it stores at each switch, and saying when it waits in the
 * reactor. Time is only measured here, by how long this thread slept. If it slept a lot longer than it asked, the whole process was stopped, as by a debugger,
 * or this thread wasn't run, and that time counts for no one. While every scheduler is waiting it sleeps until one stops, so an idle program stays idle.
 * Gooey's frame loop counts as waiting outside `frame_tasks`, since it waits for input and draws on its own schedule. A `blocking` C call parks its task or
 * is made when nothing else could be waiting. */
static void watch_waiting(bool waiting) {
    if (waiting) {
        atomic_store_explicit(&sched.waiting, true, memory_order_relaxed);
        return;
    }
    /* Both of these are in one order with the watchdog's going to sleep, so either it sees this or this sees it asleep. */
    atomic_store(&sched.waiting, false);
    if (atomic_load(&watch.asleep)) {
        pthread_mutex_lock(&watch.lock);
        pthread_cond_broadcast(&watch.wake);
        pthread_mutex_unlock(&watch.lock);
    }
}

static uint64_t watch_now(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

/* Read from another thread without its knowing, so it can be out of date, which only decides whether there's anything to say. */
#if defined(__clang__) || defined(__GNUC__)
__attribute__((no_sanitize("thread")))
#endif
static bool watch_others_waiting(const volatile Sched *s) {
    return s->run_head || s->sleepers > 0 || s->fd_waiters > 0 || s->pool_pending > 0 || s->shared_waiters > 0;
}

static void watch_say(const char *text, int len) {
    if (len > 0 && can_write(STDERR_FILENO)) (void)!write(STDERR_FILENO, text, (size_t)len);
}

#ifdef __linux__
/* The calls a held thread is most likely in, by this architecture's numbers, with whether the first argument is a descriptor. Any other is said by its number. */
static const struct {
    short nr;
    bool on_fd;
    char name[16];
} WATCH_CALLS[] = {
    {SYS_read, true, "read"}, {SYS_write, true, "write"}, {SYS_pread64, true, "pread64"}, {SYS_pwrite64, true, "pwrite64"}, {SYS_recvfrom, true, "recvfrom"},
    {SYS_sendto, true, "sendto"}, {SYS_recvmsg, true, "recvmsg"}, {SYS_sendmsg, true, "sendmsg"}, {SYS_accept4, true, "accept4"}, {SYS_connect, true, "connect"},
    {SYS_flock, true, "flock"}, {SYS_fcntl, true, "fcntl"}, {SYS_fsync, true, "fsync"}, {SYS_fdatasync, true, "fdatasync"}, {SYS_ioctl, true, "ioctl"},
    {SYS_epoll_pwait, true, "epoll_pwait"}, {SYS_futex, false, "futex"}, {SYS_nanosleep, false, "nanosleep"}, {SYS_clock_nanosleep, false, "clock_nanosleep"},
    {SYS_ppoll, false, "ppoll"}, {SYS_pselect6, false, "pselect6"}, {SYS_wait4, false, "wait4"}, {SYS_waitid, false, "waitid"}, {SYS_openat, false, "openat"},
#ifdef SYS_accept
    {SYS_accept, true, "accept"},
#endif
#ifdef SYS_epoll_wait
    {SYS_epoll_wait, true, "epoll_wait"},
#endif
#ifdef SYS_poll
    {SYS_poll, false, "poll"},
#endif
#ifdef SYS_select
    {SYS_select, false, "select"},
#endif
};
#endif

/* What a held thread is doing, as Linux says in /proc, which a thread of the same process may read without being allowed to trace it: the system call it's waiting
 * in, with its descriptor, or that it isn't waiting at all. Read only once it's found to be held. */
__attribute__((cold)) static void watch_why(const Sched *s, char *why, size_t room) {
    const char *say = "It's a loop that never waits, or C that blocks and isn't marked `blocking`", *name = "syscall";
    long long value = 0;
#ifdef __linux__
    char said[256];
    snprintf(said, sizeof said, "/proc/self/task/%d/syscall", s->tid);
    if (s->tid > 0 && sl_read_small(said, said, sizeof said) > 0) { /* the path, then what was read in its place */
        char *after;
        value = strtol(said, &after, 10);
        if (strncmp(said, "running", 7) == 0) {
            say = "It isn't waiting on the system, so it's a loop that never waits";
        } else if (after != said && value >= 0) {
            say = "It's waiting in `%s %lld`, so it's C that blocks and isn't marked `blocking`";
            for (size_t i = 0; i < sizeof WATCH_CALLS / sizeof *WATCH_CALLS; i++) {
                if (WATCH_CALLS[i].nr != value) continue;
                name = WATCH_CALLS[i].name;
                value = strtoll(after, NULL, 16);
                say = WATCH_CALLS[i].on_fd ? "It's waiting in `%s(%lld)`, so it's C that blocks and isn't marked `blocking`"
                                           : "It's waiting in `%s`, so it's C that blocks and isn't marked `blocking`";
            }
        }
    }
#else
    (void)s;
#endif
    snprintf(why, room, say, name, value);
}

__attribute__((cold)) static void *watch_thread(void *unused) {
    (void)unused;
    struct {
        unsigned turns;
        bool known, said;
        uint64_t held;
    } seen[WATCH_MAX] = {0};
    const uint64_t period = watch.limit_ns / 4;
    uint64_t last = watch_now();
    int quiet = 0; /* checks in a row with every scheduler waiting */
    char text[768], why[256];
    for (;;) {
        if (quiet >= 4) {
            pthread_mutex_lock(&watch.lock);
            atomic_store(&watch.asleep, true);
            bool all = true;
            for (int i = 0; i < atomic_load(&watch.count); i++) all = all && atomic_load(&watch.threads[i]->waiting);
            if (all) pthread_cond_wait(&watch.wake, &watch.lock);
            atomic_store(&watch.asleep, false);
            pthread_mutex_unlock(&watch.lock);
            quiet = 0;
            last = watch_now();
        }
        usleep((useconds_t)(period / 1000)); /* this thread takes no signals, so it sleeps the whole period */
        const uint64_t now = watch_now(), gap = now - last;
        last = now;
        const bool stopped = gap > period * 3;
        bool all = true;
        const int count = atomic_load(&watch.count);
        for (int i = 0; i < count; i++) {
            Sched *s = watch.threads[i];
            const unsigned turns = atomic_load_explicit(&s->turns, memory_order_relaxed);
            const bool waiting = atomic_load_explicit(&s->waiting, memory_order_relaxed);
            all = all && waiting;
            if (seen[i].said && (waiting || turns != seen[i].turns)) {
                const uint64_t ms = seen[i].held / 1000000;
                watch_say(text, snprintf(text, sizeof text, "sloppy: %s is back, after %llu.%llu s.\n", watch.names[i], (unsigned long long)(ms / 1000), (unsigned long long)(ms % 1000 / 100)));
            }
            if (waiting || !seen[i].known || turns != seen[i].turns) {
                seen[i].known = !waiting;
                seen[i].turns = turns;
                seen[i].held = 0;
                seen[i].said = false;
                continue;
            }
            if (stopped) continue;
            seen[i].held += gap;
            if (seen[i].said || seen[i].held < watch.limit_ns || !watch_others_waiting(s)) continue;
            seen[i].said = true;
            const char *where = atomic_load_explicit(&s->running_where, memory_order_relaxed);
            char task[160];
            snprintf(task, sizeof task, where ? "a task started at %s" : "%s", where ? where : watch.own_is_main[i] ? "`main`" : "a task");
            const uint64_t ms = seen[i].held / 1000000;
            watch_why(s, why, sizeof why);
            watch_say(text, snprintf(text, sizeof text,
                                     "sloppy: %s has held %s for %llu.%llu s without giving way, so nothing else there has run. %s: `sloppy debug --pid %d` shows where. "
                                     "SLOPPY_WATCHDOG_MS=off turns this off.\n",
                                     task, watch.names[i], (unsigned long long)(ms / 1000), (unsigned long long)(ms % 1000 / 100), why, (int)getpid()));
        }
        quiet = all ? quiet + 1 : 0;
    }
    return NULL;
}

/* Watches this thread's scheduler once it starts a task, and starts the watchdog with the first; until then nothing here can be kept waiting. */
__attribute__((cold)) static void watch_add(void) {
    if (sched.watched) return;
    sched.watched = true;
#ifdef __linux__
    sched.tid = (int)syscall(SYS_gettid);
#endif
    pthread_mutex_lock(&watch.lock);
    if (!watch.started) {
        watch.started = true;
        const char *setting = getenv("SLOPPY_WATCHDOG_MS");
        long ms = WATCH_DEFAULT_MS;
        if (setting && strncasecmp(setting, "off", 4) == 0) {
            ms = 0;
        } else if (setting && *setting) {
            char *end;
            ms = strtol(setting, &end, 10);
            if (ms < 0 || *end) ms = WATCH_DEFAULT_MS;
        }
        if (ms > 3600000) ms = 3600000; /* an hour, which a quarter of fits in a `usleep` */
        watch.limit_ns = (uint64_t)ms * 1000000ull;
#ifdef SL_WASM
        ms = 0; /* there's no other thread to watch from */
        watch.limit_ns = 0;
#endif
        if (ms > 0) {
#ifndef SL_WASM
            sigset_t all, previous;
            sigfillset(&all);
            pthread_sigmask(SIG_SETMASK, &all, &previous);
            pthread_t thread;
            if (pthread_create(&thread, NULL, watch_thread, NULL) == 0) pthread_detach(thread);
            else watch.limit_ns = 0;
            pthread_sigmask(SIG_SETMASK, &previous, NULL);
#endif
        }
    }
    const int count = atomic_load(&watch.count);
    if (watch.limit_ns > 0 && count < WATCH_MAX) {
        if (sl_worker_thread) {
            snprintf(watch.names[count], sizeof watch.names[count], "worker thread %d", ++watch.workers);
        } else {
            snprintf(watch.names[count], sizeof watch.names[count], "the main thread");
        }
        watch.threads[count] = &sched;
        watch.own_is_main[count] = !sl_worker_thread;
        atomic_store(&watch.count, count + 1);
        pthread_cond_broadcast(&watch.wake);
    }
    pthread_mutex_unlock(&watch.lock);
}

/* What reaches another thread is marked, with everything it reaches, by the walk in sloppy.c, which a top-level `let` uses too. A `refuse` is a type that's only safe on
 * one thread. The compiler reports it where it can see it; inside a closure given as a value, only this walk can. */
static void running_drop(SlObj *o) { (void)o; } /* it holds nothing, but this is how it's known for what it is */

static const char *share_refused(SlObj *o) {
    if (o->drop == scope_drop) return "`Scope`";
    if (o->drop == running_drop) return "`Task`";
    if (o->drop == sl_weak_slot_drop) return "`Weak`";
    return NULL;
}

/* False if it can't go, having started a panic unless `quiet`. Being marked must mean all of it was looked at, since a later walk stops there. So if it's refused, what
 * this marked is unmarked, and nothing else can have seen it yet. That makes this a list, not a stack, as long as what's marked, and a very long one isn't kept. */
static bool share_all(SlObj *root, bool quiet) {
    sl_share_add(root);
    const char *refused = NULL;
    bool waited_on = false;
    for (size_t at = 0; at < sl_share_work.len && !refused; at++) {
        SlObj *o = sl_share_work.items[at];
        waited_on = waited_on || (o->flags & SL_WAITED_ON);
        if (!o->drop) continue;
        refused = share_refused(o);
        const SlShareType *type = refused ? NULL : sl_share_type(o);
        if (type && type->refuse) refused = type->refuse;
        if (!refused && type) type->trace(o);
    }
    if (refused) {
        for (size_t at = 0; at < sl_share_work.len; at++) sl_share_work.items[at]->flags &= (uint16_t)~SL_SHARED;
    } else if (waited_on) {
        chan_count_waiters(sl_share_work.items, sl_share_work.len);
    }
    sl_share_walked();
    if (!refused) return true;
    if (quiet) return false;
    char why[200];
    snprintf(why, sizeof why, "%s is only safe on the thread that made it, so it can't go to another core", refused);
    sl_panic_soft(sl_where, why);
    return false;
}

static bool share_quietly(SlObj *root) { return share_all(root, true); }

static void share_loudly(SlObj *root) { (void)share_all(root, false); }

SlObj *(*sl_frames_for_core)(SlObj *frames, bool (*crosses)(SlObj *));

/* A strict build offers it as a `TaskLocal` is set, from whichever thread sets one, so it's written and read atomically, as the same pointer. */
void sl_offer_frames_for_core(SlObj *(*frames_for_core)(SlObj *frames, bool (*crosses)(SlObj *))) {
    __atomic_store_n(&sl_frames_for_core, frames_for_core, __ATOMIC_RELAXED);
}

/* What work going to another core inherits, held for it: this task's `TaskLocal` frames, marked as they cross, or where one holds what can't, as a `Weak`, the
 * same without it. Only a program that holds one has `sl_frames_for_core`. False after starting a panic. */
static inline __attribute__((always_inline)) bool locals_for_core(SlObj **out, bool (*share)(SlObj *, bool), bool (*quietly)(SlObj *)) {
    SlObj *locals = current_task->locals;
    *out = NULL;
    if (!locals) return true;
    SlObj *(*frames_for_core)(SlObj *, bool (*)(SlObj *)) = __atomic_load_n(&sl_frames_for_core, __ATOMIC_RELAXED);
    if (!share(locals, !!frames_for_core)) {
        if (!frames_for_core) return false;
        locals = frames_for_core(locals, quietly);
        if (locals && !share(locals, false)) {
            sl_release(locals);
            return false;
        }
        *out = locals;
        return true;
    }
    sl_retain(locals);
    *out = locals;
    return true;
}

#define GRAB_MORE_NS 50000ull
#define GRAB_LESS_NS 1000000ull

static Worker workers[MAX_WORKERS];
static int worker_count; /* under the pool's lock */
static _Atomic int workers_started;
/* The program's first thread, which is core 0 to `s.parallel(task, core:)` and takes what's given it as a worker does, though nothing's given it unless it's named. Its
 * `sched` is set under the pool's lock by the first thing it sends to another core, which comes before anything there can name it. */
static Worker first_core;
static _Thread_local int64_t this_core; /* what `Task.core()` says: 0 on the first thread, and a worker's place in `workers` plus 1 */

/* In a forked child, which has only the thread that forked: none of the parent's workers are there. */
static void workers_forget(void) {
    memset(workers, 0, sizeof workers);
    memset(&first_core, 0, sizeof first_core);
    worker_count = 0;
    atomic_store(&workers_started, 0);
    pthread_cond_init(&pool.worker_ready, NULL);
}

/* What's on its own stack never runs again once it's switched away, as nothing ever makes it runnable. It's only somewhere to start from. */
static void *worker_thread(void *arg) {
    Worker *w = arg;
    SlTask own = {0};
    current_task = thread_task = &own;
    sl_worker_thread = true;
    this_core = w - workers + 1;
    own_scope();
    sl_counts_share();
    signals_init();
    wake_listen();
    pthread_mutex_lock(&pool.mutex);
    w->sched = &sched;
    pthread_cond_broadcast(&pool.worker_ready);
    pthread_mutex_unlock(&pool.mutex);
    for (;;) schedule(false);
    return NULL;
}

/* Under the pool's lock. Workers take no signals but the ones a fault raises, which come to the thread that caused them and can't be put off. */
static void workers_ensure(int wanted) {
    if (worker_count < wanted) {
#ifdef SL_WASM
        die("WebAssembly has no threads for other cores, so `parallel` and `parallelMap` can't run there yet");
#else
        sigset_t blocked, previous;
        sigfillset(&blocked);
        sigdelset(&blocked, SIGSEGV);
        sigdelset(&blocked, SIGBUS);
        sigdelset(&blocked, SIGFPE);
        sigdelset(&blocked, SIGILL);
        pthread_sigmask(SIG_SETMASK, &blocked, &previous);
        while (worker_count < wanted) {
            Worker *w = &workers[worker_count++];
            pthread_t thread;
            if (pthread_create(&thread, NULL, worker_thread, w) != 0) die("can't start a thread for another core");
            pthread_detach(thread);
            atomic_store(&workers_started, worker_count);
        }
        pthread_sigmask(SIG_SETMASK, &previous, NULL);
#endif
    }
    for (int i = 0; i < worker_count; i++) {
        while (!workers[i].sched) pthread_cond_wait(&pool.worker_ready, &pool.mutex);
    }
}

/* How many workers there can be: the CPUs this process may use (see `sl_cpus`), up to MAX_WORKERS. */
int64_t sl_usable_cpus(void) { return sl_cpus() > MAX_WORKERS ? MAX_WORKERS : sl_cpus(); }

static void run_left(Run *r);
static void inbox_add(Sched *to, Message message);
static void crossing_began(void);

/* Called on the task that's given to a worker. Only one item at a time, and the next is taken when it's free. */
static void run_items(void *arg) {
    Message *start = arg;
    Run *r = start->run;
    Worker *w = start->worker;
    if (r->locals) {
        sl_retain(r->locals);
        sl_task_set_locals(r->locals);
    }
    /* Items that take next to nothing would spend all their time fighting over the counter and the counts of what they share, so while they're quick, it takes more at
     * a time. Items that take a while are still taken one at a time, so one slow item can't hold up others behind it. */
    int64_t grab = 1;
    for (;;) {
        const int64_t from = atomic_fetch_add_explicit(&r->next, grab, memory_order_relaxed);
        if (from >= r->count) break;
        const int64_t to = grab < r->count - from ? from + grab : r->count;
        const uint64_t began = sl_now_ns();
        SL_CLOSURE_RUN_RANGE(r->body, from, to);
        const uint64_t took = sl_now_ns() - began;
        if (took < GRAB_MORE_NS && grab < r->most) grab *= 2;
        else if (took > GRAB_LESS_NS && grab > 1) grab /= 2;
        if (SL_UNLIKELY(sl_unwinding)) {
            if (sl_unwinding == SL_UNWIND_PANIC) {
                SlString *why = sl_take_panic();
                SlString *none = NULL;
                /* It has no other holder, so it moves. The first one is what comes out. */
                if (!atomic_compare_exchange_strong(&r->panic, &none, why)) sl_release(why);
            }
            sl_unwinding = SL_UNWIND_NONE;
            atomic_store_explicit(&r->next, r->count, memory_order_relaxed);
            break;
        }
    }
    sl_task_set_locals(NULL);
    free(start);
    atomic_fetch_sub_explicit(&w->load, 1, memory_order_relaxed);
    run_left(r);
}

/* A worker's done with `r`. The last one out says so, and after that `r` is gone, as it's on the waiting task's stack. */
static void run_left(Run *r) {
    sched.jobs--;
    if (atomic_fetch_sub_explicit(&r->active, 1, memory_order_acq_rel) != 1) return;
    done_push(r->done.home, &r->done);
}

/* For `to`, which hears of it once it's woken. */
static void inbox_add(Sched *to, Message message) {
    Message *m = malloc(sizeof *m);
    if (!m) abort();
    *m = message;
    Message *head = atomic_load_explicit(&to->inbox, memory_order_relaxed);
    do m->next = head;
    while (!atomic_compare_exchange_weak(&to->inbox, &head, m));
}

static void post(Sched *to, Message message) {
    inbox_add(to, message);
    sched_wake(to);
}

static void remote_unref(Remote *r) {
    if (atomic_fetch_sub_explicit(&r->refs, 1, memory_order_acq_rel) == 1) free(r);
}

static void remote_cancel(Remote *r) {
    if (atomic_exchange(&r->cancel, true)) return;
    atomic_fetch_add_explicit(&r->refs, 1, memory_order_relaxed);
    post(r->worker->sched, (Message){.kind = CANCEL_REMOTE, .remote = r});
}

/* The task on the worker. Letting go of what it was given comes before saying it's done, since that's what the slot its result went in is held by, and whoever's waiting has an
 * ordinary hold on the result from then on, which nothing on this thread may touch. */
static void run_remote(void *arg) {
    Remote *r = arg;
    r->task = current_task;
    /* A cancel that came while it waited for its turn found no task to tell. From here on one finds this. It runs up to its first blocking point, as any task does. */
    if (atomic_load(&r->cancel)) current_task->cancelled = true;
    if (r->locals) sl_task_set_locals(r->locals);
    SL_CLOSURE_RUN(r->body);
    if (sl_unwinding == SL_UNWIND_PANIC) r->panic = sl_take_panic();
    sl_unwinding = SL_UNWIND_NONE;
    sl_release(r->body);
    sl_task_set_locals(NULL);
    r->task = NULL;
    sched.jobs--;
    atomic_fetch_sub_explicit(&r->worker->load, 1, memory_order_relaxed);
    post(r->home, (Message){.kind = REMOTE_DONE, .remote = r});
}

/* On the home thread, where the task it stands for has finished. */
static void remote_done(Remote *r) {
    SlScope *s = r->scope;
    if (r->scope_prev) {
        r->scope_prev->scope_next = r->scope_next;
    } else {
        s->remotes = r->scope_next;
    }
    if (r->scope_next) r->scope_next->scope_prev = r->scope_prev;
    SL_INVARIANT(!s->ended && s->active > 0 && r->home == &sched); /* as in `task_finish`, and it's the thread that started it that's hearing */
    s->active--;
    sched.pool_pending--;
    SlRunning *running = r->running;
    running->finished = true;
    while (running->waiters.receivers) wake_one(&running->waiters.receivers, &running->waiters.receivers_tail);
    sl_release(running);
    if (r->panic) scope_took_panic(s, r->panic);
    if (s->active == 0 && s->owner->wait == WAIT_JOIN && s->owner->joining == s) make_runnable(s->owner);
    remote_unref(r); /* the message's */
    remote_unref(r); /* the scope's */
}

static void start_given(Message *given) {
    while (given) {
        Message *m = given;
        given = m->next;
        switch (m->kind) {
        case START_RUN:
        case START_REMOTE: {
            SlTask *t = task_new(&sched.worker_scope);
            if (!t) die("can't map a stack for a task on another core");
            /* Whoever happened to be running when it arrived has nothing to do with it. */
            sl_release(t->locals);
            t->locals = NULL;
            sched.jobs++;
            if (m->kind != START_REMOTE) {
                t->c_fn = run_items;
                t->c_arg = m;
                if (m->kind == START_RUN) t->where = m->run->where;
                continue; /* it's kept, and freed when that's over */
            }
            t->c_fn = run_remote;
            t->c_arg = m->remote;
            t->where = m->remote->where;
            break;
        }
        case CANCEL_REMOTE:
            /* It may have finished since it was sent, which leaves nothing to do. */
            if (m->remote->task) {
                m->remote->task->cancelled = true;
                interrupt_task(m->remote->task);
            }
            remote_unref(m->remote);
            break;
        case REMOTE_DONE:
            remote_done(m->remote);
            break;
        case FIRE_CANCEL:
            cancel_deliver(m->cancel);
            break;
        case WAKE_TASK:
            make_runnable(m->task);
            break;
        case WAKE_FD:
            fd_wake_parked(m->fd, m->write, m->epoch);
            break;
        }
        free(m);
    }
}

/* Under the pool's lock. A new thread only if everything there is has something to do, and there's a CPU for it. One that's still starting isn't given anything:
 * `workers_ensure` lets go of the lock while it waits for that, so another thread can find it here before it has a scheduler. */
static Worker *least_busy(int cpus) {
    int best = -1;
    for (int i = 0; i < worker_count; i++) {
        if (!workers[i].sched) continue;
        if (best < 0 || atomic_load_explicit(&workers[i].load, memory_order_relaxed) < atomic_load_explicit(&workers[best].load, memory_order_relaxed)) best = i;
    }
    if (best < 0 || (atomic_load_explicit(&workers[best].load, memory_order_relaxed) > 0 && worker_count < cpus)) {
        workers_ensure(worker_count < cpus ? worker_count + 1 : worker_count);
        best = worker_count - 1;
    }
    return &workers[best];
}

/* What `s.parallel(task, core:)` says of a number that's no core. */
__attribute__((cold, noinline)) static void no_such_core(int64_t core) {
    char why[160];
    snprintf(why, sizeof why, "there's no core %lld: 0 is the program's first thread, and the others are 1 to %lld", (long long)core, (long long)sl_usable_cpus());
    sl_panic_soft(sl_where, why);
}

/* What sending `body` to another core does first: marks it shared, with all it reaches, holds this task's `TaskLocal` frames for it, and says something has
 * crossed. False after starting a panic, and `body` is still the caller's. */
static inline __attribute__((always_inline)) bool cross(SlClosure *body, SlObj **locals) {
    if (!share_all(&body->h, false) || !locals_for_core(locals, share_all, share_quietly)) return false;
    crossing_began();
    return true;
}

/* `body`, which it takes, as a task of `s` that's about to go to another core. Its `running` has a hold for the caller. */
static inline __attribute__((always_inline)) Remote *remote_new(SlScope *s, SlClosure *body, SlObj *locals) {
    SlRunning *running = sl_alloc(sizeof(SlRunning), running_drop);
    sl_retain(running); /* the one below, which is let go of when it's finished. The other is the caller's */
    Remote *r = calloc(1, sizeof *r);
    if (!r) abort();
    r->body = body;
    r->where = sl_where;
    r->home = &sched;
    r->scope = s;
    r->running = running;
    atomic_init(&r->cancel, s->cancelled);
    atomic_init(&r->refs, 2); /* the scope's, and the worker's, which is passed on to the message that says it's done */
    r->locals = locals;
    r->scope_next = s->remotes;
    if (s->remotes) s->remotes->scope_prev = r;
    s->remotes = r;
    s->active++;
    sched.pool_pending++;
    return r;
}

/* Under the pool's lock. */
static void remote_give(Remote *r, Worker *w) {
    r->worker = w;
    atomic_fetch_add_explicit(&w->load, 1, memory_order_relaxed);
    inbox_add(w->sched, (Message){.kind = START_REMOTE, .remote = r});
    sched_wake(w->sched);
}

void *sl_parallel_start(SlScope *s, SlClosure *body, int64_t core) {
    if (s->ended) {
        sl_release(body);
        sl_panic_soft(sl_where, "this scope has already ended");
        return NULL;
    }
    if (core < -1 || core > sl_usable_cpus()) {
        sl_release(body);
        no_such_core(core);
        return NULL;
    }
    signals_init();
    wake_listen();
    SlObj *locals;
    if (!cross(body, &locals)) {
        sl_release(body);
        return NULL;
    }
    Remote *r = remote_new(s, body, locals);
    SlRunning *running = r->running;

    const int cpus = (int)sl_usable_cpus();
    pthread_mutex_lock(&pool.mutex);
    if (core > 0) workers_ensure((int)core);
    remote_give(r, core > 0 ? &workers[core - 1] : core == 0 && first_core.sched ? &first_core : least_busy(cpus));
    pthread_mutex_unlock(&pool.mutex);
    return running;
}

/* `share_all` for `sl_spawn_on`, through the pointers that something crossing sets. Only then can a core other than this one be running, so a program that
 * never sends anything to another core doesn't link the walk. A refused walk unmarks what it marked, `root` included. */
static bool share_crossing(SlObj *root, bool quiet) {
    if (quiet) return __atomic_load_n(&sl_share_quietly, __ATOMIC_RELAXED)(root);
    __atomic_load_n(&sl_share_loudly, __ATOMIC_RELAXED)(root);
    return (root->flags & (SL_SHARED | SL_IMMORTAL)) != 0;
}

/* What `s.spawn(task, on: core)` says of a core that isn't running. */
__attribute__((cold, noinline)) static void not_running(int64_t core) {
    /* Not a literal, which would be kept with the rest of the file's strings in a program that never calls this. */
    static const char WHY[] = "core %lld isn't running anything of this program's, so `spawn` with `on:` can't start one. `s.parallel(task, core: %lld)` starts it";
    char why[240];
    snprintf(why, sizeof why, WHY, (long long)core, (long long)core);
    sl_panic_soft(sl_where, why);
}

void sl_spawn_on(SlScope *s, SlClosure *body, int64_t core) {
    if (core == this_core) {
        sl_scope_spawn(s, body);
        return;
    }
    if (s->ended) {
        sl_release(body);
        sl_panic_soft(sl_where, "this scope has already ended");
        return;
    }
    Worker *w = NULL;
    if (__atomic_load_n(&sl_share_loudly, __ATOMIC_RELAXED) && core >= 0) {
        pthread_mutex_lock(&pool.mutex);
        w = core == 0 ? &first_core : core <= worker_count ? &workers[core - 1] : NULL;
        if (w && !w->sched) w = NULL;
        pthread_mutex_unlock(&pool.mutex);
    }
    if (!w) {
        sl_release(body);
        not_running(core);
        return;
    }
    wake_listen();
    SlObj *locals;
    if (!share_crossing(&body->h, false) || !locals_for_core(&locals, share_crossing, __atomic_load_n(&sl_share_quietly, __ATOMIC_RELAXED))) {
        sl_release(body);
        return;
    }
    void (*const before)(void) = __atomic_load_n(&sl_before_crossing, __ATOMIC_RELAXED);
    if (before) before();
    Remote *r = remote_new(s, body, locals);
    sl_release(r->running); /* nothing waits on it here */
    pthread_mutex_lock(&pool.mutex);
    remote_give(r, w);
    pthread_mutex_unlock(&pool.mutex);
}

void sl_parallel_wait(void *handle) {
    SlRunning *running = handle;
    while (!running->finished && !cancel_due()) chan_wait(&running->waiters, &running->waiters.receivers, &running->waiters.receivers_tail, false);
    cancel_due(); /* it can have finished by panicking, which stops this task too */
}

/* The first thread can be given work from here on, in a scope of its own as a worker's is. */
static void first_core_here(void) {
    own_scope();
    pthread_mutex_lock(&pool.mutex);
    first_core.sched = &sched;
    pthread_mutex_unlock(&pool.mutex);
}

/* Something's about to go to another core. */
static void crossing_began(void) {
    if (!sl_worker_thread && !first_core.sched) first_core_here();
    sl_threads_began();
    __atomic_store_n(&sl_share_quietly, share_quietly, __ATOMIC_RELAXED);
    __atomic_store_n(&sl_share_loudly, share_loudly, __ATOMIC_RELAXED);
    void (*const before)(void) = __atomic_load_n(&sl_before_crossing, __ATOMIC_RELAXED);
    if (before) before();
}

void sl_parallel_for(SlClosure *body, int64_t count, int64_t limit) {
    if (count <= 0 || cancel_due()) return;
    signals_init();
    wake_listen();
    SlTask *self = current_task;
    SlObj *locals;
    if (!cross(body, &locals)) return;

    int wanted = (int)sl_usable_cpus();
    if (limit > 0 && limit < wanted) wanted = (int)limit;
    if (count < wanted) wanted = (int)count;

    /* On this stack, which stays put while the task is parked. */
    Run run = {.body = body, .locals = locals, .where = sl_where, .count = count, .most = count / (wanted * 4) + 1, .done = {.task = self, .home = &sched}};
    atomic_init(&run.next, 0);
    atomic_init(&run.active, wanted);
    atomic_init(&run.panic, NULL);

    self->wait = WAIT_BLOCKING;
    sched.pool_pending++;
    Sched *told[MAX_WORKERS];
    bool chosen[MAX_WORKERS] = {false};
    pthread_mutex_lock(&pool.mutex);
    workers_ensure(wanted);
    for (int n = 0; n < wanted; n++) {
        int best = -1;
        for (int i = 0; i < worker_count; i++) {
            if (!chosen[i] && (best < 0 || atomic_load_explicit(&workers[i].load, memory_order_relaxed) < atomic_load_explicit(&workers[best].load, memory_order_relaxed))) best = i;
        }
        chosen[best] = true;
        atomic_fetch_add_explicit(&workers[best].load, 1, memory_order_relaxed);
        inbox_add(workers[best].sched, (Message){.kind = START_RUN, .run = &run, .worker = &workers[best]});
        told[n] = workers[best].sched;
    }
    for (int n = 0; n < wanted; n++) sched_wake(told[n]);
    pthread_mutex_unlock(&pool.mutex);

    schedule(false);
    SL_INVARIANT(!run.done.task); /* as in `sl_blocking`: the workers have `run`, which is on this stack, until the last of them says it's done */
    sl_release(locals);

    SlString *panic = atomic_load(&run.panic);
    if (panic) unwind_with(panic);
    cancel_due();
}

int sl_io_error(int fd) {
#ifdef SL_WASM
    (void)fd;
    return ENOTSUP;
#else
    int failed = 0;
    socklen_t size = sizeof failed;
    return getsockopt(fd, SOL_SOCKET, SO_ERROR, &failed, &size) != 0 ? errno : failed;
#endif
}

/* Linux's TIOCOUTQ is what's queued that the other end hasn't acknowledged, for TCP, or hasn't read, for a Unix socket as a simulated test has. macOS says what's
 * in the socket's buffer. Either goes down as the other end takes it. */
int64_t sl_io_unsent(int fd) {
#if defined(SL_WASM)
    (void)fd;
    return -1;
#elif defined(__APPLE__)
    int queued = 0;
    socklen_t size = sizeof queued;
    return getsockopt(fd, SOL_SOCKET, SO_NWRITE, &queued, &size) == 0 ? queued : -1;
#else
    int queued = 0;
    return ioctl(fd, TIOCOUTQ, &queued) == 0 ? queued : -1;
#endif
}

SlFdWait sl_fd_wait_connect(int fd, uint64_t deadline_ns, int *failed) {
    *failed = 0;
    for (;;) {
        const SlFdWait waited = sl_fd_wait(fd, true, deadline_ns);
        if (waited != SL_FD_READY) return waited;
        *failed = sl_io_error(fd);
        if (*failed) return waited;
#ifdef SL_WASM
        return waited;
#else
        struct sockaddr_storage peer;
        socklen_t size = sizeof peer;
        if (sl_io_getpeername(fd, (struct sockaddr *)&peer, &size) == 0) return waited;
        if (errno != ENOTCONN) {
            *failed = errno;
            return waited;
        }
#endif
    }
}

#ifdef SL_SIM
/*
 * A simulated test's network. A socket in one is the system's own, between two ends in this process, named after the port it was asked for. So nothing leaves the
 * process, two tests can't meet, and a port is free however many runs want it. The system still holds what's been written and says who can read, so the libraries
 * above run as they do against a real peer. What's simulated is the rest: the clock, whose turn it is, and reads and writes that take less than they were offered.
 * One address is as good as another here, so a name is only a port.
 */
typedef struct SimSocket {
    bool made, shut; /* and whether it's been shut down, which a listener of the system's own kind doesn't say the way TCP's does */
    struct sockaddr_in at, peer;
} SimSocket;

static _Thread_local struct {
    SimSocket *sockets;
    int cap;
    uint16_t next_port;
} sim_net;

static SimSocket *sim_socket_at(int fd) {
    if (fd >= sim_net.cap) {
        int cap = sim_net.cap ? sim_net.cap : 64;
        while (cap <= fd) cap *= 2;
        sim_net.sockets = realloc(sim_net.sockets, (size_t)cap * sizeof *sim_net.sockets);
        if (!sim_net.sockets) abort();
        memset(sim_net.sockets + sim_net.cap, 0, (size_t)(cap - sim_net.cap) * sizeof *sim_net.sockets);
        sim_net.cap = cap;
    }
    return &sim_net.sockets[fd];
}

static bool sim_made(int fd) { return fd >= 0 && fd < sim_net.cap && sim_net.sockets[fd].made; }

/* An IPv6 address has its port in the same place as an IPv4 one, which is all that's read of either. */
static struct sockaddr_in sim_loopback(uint16_t port) {
    struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons(port)};
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    return a;
}

/* Linux has names that aren't files, which go when the socket does. Elsewhere it's a file, short enough for the 104 bytes a path gets on macOS. */
static socklen_t sim_name(uint16_t port, struct sockaddr_un *name) {
    memset(name, 0, sizeof *name);
    name->sun_family = AF_UNIX;
#ifdef __linux__
    const int length = snprintf(name->sun_path + 1, sizeof name->sun_path - 1, "sloppy-sim-%d-%llu-%u", (int)getpid(), (unsigned long long)sim.seed, (unsigned)port);
    return (socklen_t)(offsetof(struct sockaddr_un, sun_path) + 1 + (size_t)length);
#else
    snprintf(name->sun_path, sizeof name->sun_path, "/tmp/sloppy-sim-%d-%llu-%u", (int)getpid(), (unsigned long long)sim.seed, (unsigned)port);
    return (socklen_t)sizeof *name;
#endif
}

int sl_io_socket(int family, int type) {
    if (!sim.on) return socket(family, type, 0);
    if (type != SOCK_STREAM) { /* a datagram is sent to an address, and there are none here */
        errno = EPROTONOSUPPORT;
        return -1;
    }
    const int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd >= 0) *sim_socket_at(fd) = (SimSocket){.made = true};
    return fd;
}

int sl_io_bind(int fd, const struct sockaddr *at, uint32_t len) {
    if (!sim.on || !sim_made(fd)) return bind(fd, at, len);
    uint16_t port = ntohs(((const struct sockaddr_in *)at)->sin_port);
    if (port == 0) port = sim_net.next_port++;
    struct sockaddr_un name;
    const socklen_t size = sim_name(port, &name);
#ifndef __linux__
    unlink(name.sun_path);
#endif
    if (bind(fd, (struct sockaddr *)&name, size) != 0) return -1;
    sim_socket_at(fd)->at = sim_loopback(port);
    return 0;
}

int sl_io_listen(int fd, int backlog) { return listen(fd, backlog); }

int sl_io_connect(int fd, const struct sockaddr *to, uint32_t len) {
    if (!sim.on || !sim_made(fd)) return connect(fd, to, len);
    const uint16_t port = ntohs(((const struct sockaddr_in *)to)->sin_port);
    struct sockaddr_un name;
    const socklen_t size = sim_name(port, &name);
    if (connect(fd, (struct sockaddr *)&name, size) != 0) {
        if (errno == ENOENT) errno = ECONNREFUSED; /* nobody's listening, said the way a file says it */
        return -1;
    }
    SimSocket *s = sim_socket_at(fd);
    s->peer = sim_loopback(port);
    if (s->at.sin_port == 0) s->at = sim_loopback(sim_net.next_port++);
    return 0;
}

static int sim_accepted(int fd, int taken) {
    if (sim.on && sim_made(fd)) {
        if (taken >= 0) {
            const struct sockaddr_in at = sim_socket_at(fd)->at;
            *sim_socket_at(taken) = (SimSocket){.made = true, .at = at, .peer = sim_loopback(sim_net.next_port++)};
        } else if (errno == EAGAIN && sim_socket_at(fd)->shut) {
            /* A TCP listener that's been shut down refuses with EINVAL, which is how a server hears it's been stopped. This kind only says there's nobody yet, for good. */
            errno = EINVAL;
        }
    }
    return taken;
}

int sl_io_accept(int fd) { return sim_accepted(fd, accept(fd, NULL, NULL)); }
#ifndef __APPLE__
int sl_io_accept_ready(int fd) { return sim_accepted(fd, accept4(fd, NULL, NULL, SOCK_NONBLOCK | SOCK_CLOEXEC)); }
#endif

/* Which address a socket has, or its other end has, as it would have been told it by the system. */
static int sim_address(int fd, bool peer, struct sockaddr *into, uint32_t *len) {
    if (!sim.on || !sim_made(fd)) return peer ? getpeername(fd, into, len) : getsockname(fd, into, len);
    const SimSocket *s = sim_socket_at(fd);
    const struct sockaddr_in a = peer ? s->peer : s->at;
    if (peer && a.sin_port == 0) {
        errno = ENOTCONN;
        return -1;
    }
    const struct sockaddr_in said = a.sin_family ? a : sim_loopback(0);
    memcpy(into, &said, *len < sizeof said ? *len : sizeof said);
    *len = sizeof said;
    return 0;
}

int sl_io_getsockname(int fd, struct sockaddr *into, uint32_t *len) { return sim_address(fd, false, into, len); }
int sl_io_getpeername(int fd, struct sockaddr *into, uint32_t *len) { return sim_address(fd, true, into, len); }

/* One time in four, less is taken than there was room for, as a network may do. The reactor only says when a socket changes, and this one hasn't: the rest is
 * still there. So it's marked ready again, or whoever waits for more would wait for good. */
static size_t sim_less(int fd, size_t most, bool write) {
    if (!sim.on || most < 2 || !sim_made(fd) || sim_random() % 4 != 0) return most;
    if (fd < sched.fd_cap && sched.fds[fd].registered) {
        if (write) {
            sched.fds[fd].write_ready = true;
        } else {
            sched.fds[fd].read_ready = true;
        }
    }
    return 1 + sim_random() % (most - 1);
}

int64_t sl_io_read(int fd, void *into, size_t room) { return read(fd, into, sim_less(fd, room, false)); }
int64_t sl_io_peek(int fd, void *into, size_t room) { return recv(fd, into, room, MSG_PEEK | MSG_DONTWAIT); }
int64_t sl_io_write(int fd, const void *from, size_t len) { return send(fd, from, sim_less(fd, len, true), MSG_NOSIGNAL); }

/* Several pieces at once go as they are, or as some of the first of them. */
int64_t sl_io_sendmsg(int fd, const struct msghdr *message) {
    if (message->msg_iovlen > 0 && message->msg_iov[0].iov_len > 1) {
        const size_t whole = message->msg_iov[0].iov_len, some = sim_less(fd, whole, true);
        if (some < whole) return send(fd, message->msg_iov[0].iov_base, some, MSG_NOSIGNAL);
    }
    return sendmsg(fd, message, MSG_NOSIGNAL);
}

int64_t sl_io_write_more(int fd, const void *from, size_t len) { return sl_io_write(fd, from, len); }

/* The file is read here and written as any write is, so a peer gets it in the pieces a simulated network makes. What a piece doesn't get written is read again
 * next time, as the system's own call leaves `*at` after only what went. */
int64_t sl_io_sendfile(int fd, int file, int64_t *at, size_t len) {
    static _Thread_local char piece[16384];
    const ssize_t got = pread(file, piece, len < sizeof piece ? len : sizeof piece, (off_t)*at);
    if (got <= 0) return got;
    const int64_t sent = sl_io_write(fd, piece, (size_t)got);
    if (sent > 0) *at += sent;
    return sent;
}

int sl_io_shutdown(int fd, int how) {
    if (sim.on && sim_made(fd)) sim_socket_at(fd)->shut = true;
    return shutdown(fd, how);
}

int sl_io_close(int fd) {
    if (sim.on && sim_made(fd)) {
#ifndef __linux__
        SimSocket *s = sim_socket_at(fd);
        struct sockaddr_un name, bound;
        socklen_t size = sizeof bound;
        /* Only the one that listens there has the file: what it accepted has the port too. */
        if (s->at.sin_port != 0 && getsockname(fd, (struct sockaddr *)&bound, &size) == 0 && bound.sun_path[0] != 0) {
            sim_name(ntohs(s->at.sin_port), &name);
            unlink(name.sun_path);
        }
#endif
        *sim_socket_at(fd) = (SimSocket){0};
    }
    return close(fd);
}

bool sl_sim_test(bool (*test)(void)) {
    if (sl_worker_thread) die("a simulated test has to start on the program's first thread");
    const char *only = getenv("SLOPPY_SIM_SEED"), *many = getenv("SLOPPY_SIM_SEEDS");
    const uint64_t first = only ? strtoull(only, NULL, 10) : 1;
    uint64_t count = only ? 1 : many ? strtoull(many, NULL, 10) : 100;
    if (count == 0) count = 1;
    bool passed = true;
    for (uint64_t seed = first; passed && seed - first < count; seed++) {
        sim.on = true;
        sim.runs++;
        sim.seed = sim.state = seed;
        sim.began = sim.now;
        sim.sockets = false;
        sim_net.next_port = 40000;
        if (sim_net.sockets) memset(sim_net.sockets, 0, (size_t)sim_net.cap * sizeof *sim_net.sockets);
        sim_set_now(sim.now);
        passed = test();
        sim.on = false;
        sl_clock_release();
        if (!passed) {
            fflush(stdout);
            fprintf(stderr, "a simulated test failed with seed %llu: `sloppy test --seed %llu` runs only that one\n", (unsigned long long)seed, (unsigned long long)seed);
        }
    }
    return passed;
}
#endif

#ifdef SL_BLOCKING_C
/* What `sl_cancelled` says, for C that a `blocking fn` calls: see SL_BLOCKING_C in tasks.h. Elsewhere C that asks gets a weak one that says false. */
static _Thread_local SlBlockingCallNow *blocking_now;

bool sl_cancelled(void) {
    SlBlockingCallNow *now = blocking_now;
    if (!now || !atomic_load_explicit(&now->stop, memory_order_relaxed)) return false;
    now->said = true;
    return true;
}

static void blocking_call(void *arg) {
    SlBlockingCallNow *call = arg;
    SlBlockingCallNow *was = blocking_now;
    blocking_now = call;
    call->fn(call->arg);
    blocking_now = was;
}

/* `sl_blocking_extern`, where C can ask. It's made where and as it would be, and C is told its task is cancelled: from the start if it already was, and on
 * the pool as soon as it is. A call made here is told what was so when it started, as nothing else on this thread runs meanwhile. One inside `update` or a
 * `defer` can't stop, so it's told false. When C was told true, the task stops as soon as it's back, and the generated code releases what came back. */
static void sl_blocking_extern_told(void (*fn)(void *), void *arg) {
    SlTask *t = current_task;
    SlBlockingCallNow call = {fn, arg, (t->cancelled || t->interrupted) && t->shield == 0 && t->held == 0, false};
    bool here = alone() || t->held > 0;
#ifdef SL_WASM
    here = true;
#endif
#ifdef SL_SIM
    if (sim.on) here = true;
#endif
    if (here) {
        blocking_call(&call);
    } else {
        t->blocking_now = &call;
        pool_park(blocking_call, &call);
        t->blocking_now = NULL;
    }
    if (call.said) cancel_due();
}
#endif

int64_t sl_task_core(void) { return this_core; }
