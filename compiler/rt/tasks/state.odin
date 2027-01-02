// Tasks: coroutines with a stack of their own on one scheduler per thread, structured by scopes, with channels, a reactor on epoll or kqueue, a pool for calls
// that block, and work on other cores.
//
// There's no scheduler stack. A task that parks picks the next one itself and switches straight to it, polling the reactor on its own stack if nothing can run.
// So `main` stays an ordinary task on the process's big stack, and each park costs one switch. Panics and cancels unwind through generated code, which looks at
// `sl_unwinding` after anything that can fail or wait.
//
// This file has what the parts of it share: what a task is, what it can wait for and what a thread's scheduler keeps. Nothing here runs.
package tasks

import "core:sync"

import "../abi"
import "../core"
import "../libc"

WASI :: ODIN_OS == .WASI // one thread, no signals, no guard pages and no descriptor to wait on, so its reactor only sleeps

WORKERS_MOST :: 256

Scope :: abi.Scope(Task, Remote, On_End)
Channel :: abi.Channel(Task)
Cancel :: abi.Cancel(Cancel_Run)

Wait :: enum u8 { Nothing, Channel, Sleep, Join, Blocking, Descriptor }

// The layouts of `abi` are spelled out in here, as the compiler can't follow a circle through their shorter names.
Task :: struct {
	sp:                           rawptr, // where its stack is while it isn't running
	stack:                        [^]u8, // the mapping, with the guard at its low end. nil for a thread's own task, which is on the thread's stack
	closure:                      ^abi.Closure,
	run:                          proc "c" (rawptr), // in place of `closure`, for what the runtime runs as a task itself, with nothing counted to leave behind
	run_arg:                      rawptr,
	run_next:                     ^Task, // in the run queue, among the finished or among the free
	scope_next, scope_prev:       ^Task,
	scope:                        ^abi.Scope(Task, Remote, On_End),
	home:                         ^Scheduler, // the thread it's on, for whoever wakes it

	wait:                         Wait,
	runnable, cancelled:          bool,
	finished:                     bool, // it's run to its end, and only its stack is waiting to go: nothing may wake it or switch to it again
	unwinding:                    abi.Unwinding, // `sl_unwinding` while it isn't running
	timed_out:                    bool, // the wait for a descriptor ended at its deadline

	wait_sending:                 bool, // it's among the channel's senders, and not its receivers
	wait_counted:                 bool, // it's one of `shared_waiters`, as its channel was shared when it parked or went to another core since
	promised:                     bool, // it was woken for an item that's being kept for it: set and read under the channel's lock, if it has one
	wait_channel:                 ^abi.Channel(Task), // nil once it's been taken off the list, which on a shared channel can be by another thread
	parked_on:                    ^abi.Channel(Task), // which channel it's waiting on, whoever's taken it off the list since
	wait_next, wait_prev:         ^Task,

	joining:                      ^abi.Scope(Task, Remote, On_End), // the scope it's waiting on, so cancelling can reach down through it
	alarm:                        ^Alarm, // that of its sleep, or of a limit on how long a wait can last

	wait_fd:                      i32,
	fd_deadline:                  u64, // or 0 for none
	deadline_next, deadline_prev: ^Task,

	// How many scopes this task owns whose tasks have panicked. It stops it like a cancel until those scopes have ended, but it's not a cancel: catching the
	// panic carries on, unless it was cancelled as well.
	interrupted:                  i32,
	shield:                       i32, // inside this many `defer`s, so cancelling only takes effect afterwards
	held:                         i32, // inside this many `sl_hold_still`, each of which is also one of `interrupted`
	held_where:                   cstring, // the line that called the innermost of those
	held_why:                     cstring, // what giving way there is a panic with. It's here so that only a program where something holds a task has the text

	panic:                        ^abi.String,
	locals:                       ^abi.Object, // `TaskLocal`'s frames, only ever read through the current task, so a switch has nothing to do for them
	shown:                        i64, // how deep it is in marshalling something to be shown: the task's own, as a type's `marshal` can wait
	answering:                    rawptr, // the HTTP connection it's answering, if any, which nothing here looks inside
	blocking:                     ^Blocking_Call, // the call it's parked for on the pool, if that's C that can ask whether it's cancelled
	place:                        cstring, // the line that started it, for the watchdog to say, or nil for a thread's own task
	using seen:                   Seen_By_Sanitizer,
}

// What a sanitizer has to be told of at each switch.
when core.ADDRESS_SANITIZER {
	Seen_By_Sanitizer :: struct {
		fake_stack, stack_bottom: rawptr,
		stack_room:               uint,
	}
} else when core.THREAD_SANITIZER {
	Seen_By_Sanitizer :: struct {
		fiber: rawptr,
	}
} else {
	Seen_By_Sanitizer :: struct {}
}

// Who a timer wakes: a task, or a run under a `Cancel` with a deadline. Either clears itself here when it no longer waits, and the timer owns this, so the
// timer can outlive them safely.
Alarm :: struct {
	task:      ^Task,
	run:       ^Cancel_Run,
	next_free: ^Alarm,
}

Timer :: struct {
	deadline: u64,
	alarm:    ^Alarm,
}

// What a scope's `onEnd` was given.
On_End :: struct {
	next:    ^On_End,
	closure: ^abi.Closure,
}

// One `c.run(...)`, on the stack of the task running it.
Cancel_Run :: struct {
	cancel:     ^abi.Cancel(Cancel_Run),
	task:       ^Task,
	home:       ^Scheduler,
	alarm:      ^Alarm, // for the deadline, while this is running
	next, prev: ^Cancel_Run,
	fired:      bool,
}

Pool_Job :: struct {
	run:       proc "c" (rawptr),
	arg:       rawptr,
	task:      ^Task, // the one that waits for it, or nil
	home:      ^Scheduler, // whose `done` it goes back on, as a task stays on the thread it started on
	next:      ^Pool_Job,
	queued_at: u64, // by the coarse clock
}

// One of the pool's threads, on its own stack, as it's there for good.
@(private)
Pool_Thread :: struct {
	next: ^Pool_Thread,
	told: sync.Atomic_Sema, // that there's a job
}

// One `blocking` C call: what it calls, and what `sl_cancelled` reads while it runs. A cancel sets `stop`, atomically, from the task's own thread, and `said`
// is that C was told. The task reads `said` once the call is back, which `done` orders after the pool thread's write.
Blocking_Call :: struct {
	run:        proc "c" (rawptr),
	arg:        rawptr,
	stop, said: bool,
}

Fd_State :: struct {
	reader, writer:          ^Task,
	gone:                    ^abi.Cancel(Cancel_Run), // cancelled when the other end hangs up, and held until it's unwatched
	read_ready, write_ready: bool,
	hung_up:                 bool, // the other side is done sending: no further edge is coming, so waiting to read would wait forever
	registered:              bool,
	once:                    bool, // only for the waits that C has on it now, as it may be closed after any of them: see `sl_wait_fd`
	shared:                  bool, // other threads wait on it too, so it's not this one's to close after a fork: see `sl_fd_join`
	epoch:                   u64, // which registering of the number this is, unique across threads, so a wake meant for one that's gone finds another
}

// One `parallelMap`, on the stack of the task waiting for it. Workers take the next items when they're free, which evens out the load without moving a task.
// What's said to be atomic is only ever reached through `intrinsics.atomic_*`, here and below.
Run :: struct {
	body:        ^abi.Closure,
	locals:      ^abi.Object,
	place:       cstring, // the line that asked, which each worker's task says it was started at
	count, most: i64, // `most` is as many as a worker takes at once
	next:        i64, // atomic
	active:      i32, // atomic: the workers still at it
	panic:       ^abi.String, // atomic: the first, which moves to whoever's waiting
	done:        Pool_Job,
}

Worker :: struct {
	scheduler: ^Scheduler, // set once it's running, under the pool's lock
	load:      i32, // atomic
}

// One `s.parallel`. Whoever started it has it in the scope's list. The worker has it from the message that starts it until the one saying it's done. A task on
// either thread only ever touches its own half, so they talk through messages.
Remote :: struct {
	body:                   ^abi.Closure,
	locals:                 ^abi.Object,
	place:                  cstring,
	home:                   ^Scheduler,
	worker:                 ^Worker,
	scope:                  ^abi.Scope(Task, Remote, On_End), // lent: it waits for this
	running:                ^Running,
	scope_next, scope_prev: ^Remote, // on the home thread
	task:                   ^Task, // on the worker, while it's running
	panic:                  ^abi.String, // the worker's until it says it's done
	cancel:                 bool, // atomic
	refs:                   i32, // atomic
}

// What's waited on: all the runtime knows of a `Task<T>`. It's the home thread's alone.
Running :: struct {
	using object: abi.Object,
	finished:     bool,
	waiters:      abi.Channel(Task), // only for its list of who's waiting
}

// What another thread gives this one. Tasks don't move, so this is how anything gets onto a thread. They're taken in the order they were sent.
Message :: struct {
	next: ^Message,
	what: Given,
}
Given :: union { Start_Run, Start_Remote, Cancel_Remote, Remote_Done, Fire_Cancel, Wake_Task, Wake_Fd }
Start_Run :: struct { run: ^Run }
Start_Remote :: struct { remote: ^Remote }
Cancel_Remote :: struct { remote: ^Remote }
Remote_Done :: struct { remote: ^Remote }
Fire_Cancel :: struct { cancel: ^abi.Cancel(Cancel_Run) }
Wake_Task :: struct { task: ^Task }
Wake_Fd :: struct { // which side of it, and as what it was registered
	fd:    i32,
	write: bool,
	epoch: u64,
}

STACKS_KEPT :: 1024

// One per thread. It starts all zero, so it adds nothing to a program's file however big it gets, and a thread that only ever runs C doesn't touch it.
Scheduler :: struct {
	own:                          Task, // what's on this thread's own stack: `main`, or where a worker starts from
	run_head, run_tail:           ^Task, // those that can run, in the order of their turns
	finished:                     ^Task,
	stack_size:                   uint, // the guard's included
	free_stacks:                  [STACKS_KEPT][^]u8,
	free_stack_count:             int,
	// Of the stacks kept, the first `free_stacks_clean` hold no pages, and `free_stacks_low` is the fewest there have been since `stacks_looked_at`, so those
	// have gone unused since then. See `stacks_idle`.
	free_stacks_clean:            int,
	free_stacks_low:              int,
	stacks_looked_at:             u64,
	free_alarms:                  ^Alarm,
	free_tasks:                   ^Task, // reaped, for the next spawn here: as many as there are stacks kept
	free_task_count:              int,
	next_poll:                    u64,
	fs_here:                      u32, // file system calls answered without the pool, counted to decide how often they give way

	timers:                       []Timer, // the first `timer_count` are a heap, the soonest first, and the rest is room
	timer_count:                  int,
	cancelled_timers:             int, // in the heap, waiting for a deadline that doesn't matter any more
	sleepers:                     int,

	reactor_fd:                   libc.FD, // an epoll instance, or a kqueue
	fds:                          []Fd_State, // by number, for those that have been waited on and those below them
	fd_waiters:                   int,
	deadlines:                    ^Task, // tasks waiting on a descriptor with a deadline, swept now and then rather than kept sorted
	next_sweep:                   u64,

	// What other threads hand this one: pushed by any of them and taken whole here, newest first, so no lock is shared between threads that don't talk. It's
	// all atomic, and nothing else is in its cache line, as other cores write it while this one runs.
	using handed:                 struct {
		_:            [64]u8,
		done:         ^Pool_Job,
		inbox:        ^Message,
		wake_pending: bool, // the reactor's been woken and hasn't looked yet, so the next wake would be a wasted write
		_:            [64]u8,
	},

	pool_pending:                 int,
	wake_fd:                      libc.FD,
	wake_ready:                   bool,
	signals_ready, reactor_ready: bool,
	signal_stack:                 [^]u8,

	jobs:                         int, // on a worker, what it was given that hasn't finished, so that having nothing to do can be told from being stuck
	shared_waiters:               int, // tasks here waiting on a channel that another thread can wake
	worker_scope:                 abi.Scope(Task, Remote, On_End),

	// What the watchdog reads from its own thread: how many times this one has come back to choose what runs next, whether it's waiting with nothing to run,
	// and where the task it's running was started. Only this thread writes them, so a relaxed store is a plain one. They're atomic.
	turns:                        u32,
	waiting:                      bool,
	running_place:                cstring,
	watched:                      bool,
	tid:                          i32, // the system's number for this thread, for the watchdog to look it up by
}

@(private, thread_local = "localexec")
scheduler: Scheduler

// lld leaves a page in the file, 64 KB on ARM64, before what follows thread-locals that are aligned to more than that is. So nothing in it says `#align`.
#assert(align_of(Scheduler) == 8)

// The one that's running on this thread. It's `&scheduler.own` from `sl_tasks_use` on, or from where a worker starts, and nil on a thread that only runs C.
@(private, thread_local = "localexec")
current_task: ^Task

// What's shared between threads goes by one of a set of these, each with a cache line of its own, as cores that hold different ones would otherwise wait for
// each other. Locks are core:sync's `Atomic_Mutex`, which is its `Mutex` without what that tells Valgrind each time it's taken and let go.
@(private)
Apart_Lock :: struct #align (64) {
	using lock: sync.Atomic_Mutex,
}

@(private)
lock_of :: proc "contextless" (o: ^abi.Object, locks: ^[64]Apart_Lock) -> ^sync.Atomic_Mutex {
	return &locks[core.sl_hash_int(u64(uintptr(o))) % len(locks)]
}

// The blocking pool is the process's, whichever thread asks. Workers start under the same lock.
@(private)
pool: struct {
	lock:         sync.Atomic_Mutex,
	worker_ready: sync.Atomic_Cond,
	head, tail:   ^Pool_Job, // the jobs waiting for a thread
	queued:       int, // how many those are
	idle:         ^Pool_Thread, // the threads waiting for a job
	coming:       int, // threads on their way to the queue: woken for a job, or only just started
	threads:      int,
	most:         int, // how many threads there can be
	started:      bool,
}

// The watchdog's.
WATCHED_MOST :: 260

@(private)
watch: struct {
	lock:    sync.Atomic_Mutex,
	wake:    sync.Atomic_Cond,
	threads: [WATCHED_MOST]^Scheduler,
	worker:  [WATCHED_MOST]i32, // which worker each of them is, from 1, or 0 for the thread that `main` is on
	count:   int, // atomic
	workers: i32,
	asleep:  bool, // atomic: until a scheduler stops waiting
	started: bool,
	limit:   u64, // in nanoseconds, or 0 if it's off
}
