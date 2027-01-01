package tasks

import "base:intrinsics"
import "core:sync"

import "../abi"
import "../core"
import "../libc"

// The blocking pool: a few threads for the calls that can't say how far they've got, while the tasks that made them are parked and the rest run.
//
// It starts with POOL_THREADS. Once the oldest job waiting has waited POOL_WAITED, it starts as many more as there are jobs waiting, up to as many as the CPUs
// the process may use. They're there for good once started, as a worker is.

@(private = "file")
POOL_THREADS :: 4
@(private = "file")
POOL_WAITED :: 2 * MILLISECOND

@(private = "file")
pool_thread :: proc "c" (_: rawptr) -> rawptr {
	self: Pool_Thread
	sync.lock(&pool.lock)
	pool.coming -= 1
	for {
		for pool.head == nil {
			self.next = pool.idle
			pool.idle = &self
			sync.unlock(&pool.lock)
			sync.atomic_sema_wait(&self.told)
			sync.lock(&pool.lock)
			pool.coming -= 1
		}
		job := pool.head
		pool.head = job.next
		pool.queued -= 1
		if pool.head == nil do pool.tail = nil
		else do pool_catch_up(coarse_now()) // a burst of slow jobs, with nothing added after it, is seen here
		sync.unlock(&pool.lock)

		job.run(job.arg)
		if job.task != nil do done_push(job.home, job)
		else do libc.free(job)
		sync.lock(&pool.lock)
	}
}

// Under the pool's lock. Past the first few, a thread that can't be started leaves the jobs to the ones there are, and no more are tried.
@(private = "file")
pool_grow :: proc "contextless" (to: int) {
	when WASI {
		die("WebAssembly has no threads for the blocking pool")
	} else {
		// Signals belong to the scheduler's thread, which has the alternate stack.
		all, previous: libc.sigset_t
		libc.sigfillset(&all)
		libc.pthread_sigmask(.SETMASK, &all, &previous)
		defer libc.pthread_sigmask(.SETMASK, &previous, nil)
		for pool.threads < to {
			thread: libc.pthread_t
			if libc.pthread_create(&thread, nil, pool_thread, nil) != .NONE {
				if pool.threads < POOL_THREADS do die("can't start the blocking pool")
				pool.most = pool.threads
				return
			}
			libc.pthread_detach(thread)
			pool.threads += 1
			pool.coming += 1
		}
	}
}

@(private = "file")
pool_start :: proc "contextless" () {
	wake_listen()
	cpus := int(sl_usable_cpus())
	sync.guard(&pool.lock)
	if pool.started do return
	pool.started = true
	pool.most = max(cpus, POOL_THREADS)
	pool_grow(POOL_THREADS)
}

// Under the pool's lock, when a job's added, when a thread's done with one, and from `pool_look` in between. With more jobs in the queue than threads coming
// for one, some have to wait. The pool grows only once the oldest has waited a while, which is when its threads are held by something slow, and not while
// they're getting through many quick jobs: 64 tasks listing one directory took 1.4 s on 4 threads and 2.0 s when the pool grew whenever all 4 were busy, as the
// kernel has them take turns on it. No more threads than CPUs, as the pool also runs work that keeps a core busy, such as hashing a password in 19 MiB.
@(private = "file")
pool_catch_up :: proc "contextless" (now: u64) {
	short_of := pool.queued - pool.coming
	if short_of > 0 && pool.threads < pool.most && now - pool.head.queued_at >= POOL_WAITED do pool_grow(min(pool.threads + short_of, pool.most))
}

// For a scheduler with something on the pool. When all the threads are held by something slow, one more job has nothing after it that would have the pool grow,
// so this does once it's waited long enough. Gives how long until then, in ms, or -1 with nothing to come back for.
@(private)
pool_look :: proc "contextless" () -> i64 {
	sync.guard(&pool.lock)
	if pool.head == nil do return -1
	now := coarse_now()
	pool_catch_up(now)
	waited := now - pool.head.queued_at
	if waited >= POOL_WAITED || pool.queued <= pool.coming || pool.threads >= pool.most do return -1
	return i64((POOL_WAITED - waited) / MILLISECOND + 1)
}

@(private = "file")
pool_add :: proc "contextless" (job: ^Pool_Job) {
	job.queued_at = coarse_now()
	sync.guard(&pool.lock)
	if pool.tail != nil do pool.tail.next = job
	else do pool.head = job
	pool.tail = job
	pool.queued += 1
	idle := pool.idle
	if idle == nil {
		pool_catch_up(job.queued_at)
		return
	}
	pool.idle = idle.next
	pool.coming += 1
	// Under the lock, unlike elsewhere. Where every CPU is busy, the kernel can give the woken thread this one's. It gets no job until the lock is free, so it
	// gives the CPU back, and whoever adds a few jobs goes on adding them. Told afterwards, eight tasks with a short call each took a quarter to a half
	// longer. If a thread that's done with another job takes this one meanwhile, that's sooner than the woken one could have, which then waits again.
	sync.atomic_sema_post(&idle.told)
}

// Runs a blocking C function on the pool and parks this task until it's done. It can't be interrupted once started, since the job and what it reads and writes
// are on this task's stack, so a cancel takes effect once it's back. It mustn't touch Sloppy objects, whose counts aren't atomic.
@(private)
pool_park :: proc "contextless" (run: proc "c" (rawptr), arg: rawptr) {
	pool_start()
	t := current_task
	// On this stack, which stays put while the task is parked.
	job := Pool_Job{run = run, arg = arg, task = t, home = &scheduler}
	core.invariant(!t.runnable) // as in `sl_sleep_ns`, and here what it would come back to is a job that a pool thread still has
	t.wait = .Blocking
	scheduler.pool_pending += 1
	pool_add(&job)
	schedule()
	// Woken by anything but the job coming back, this would return with a pool thread still reading and writing what's on this stack.
	core.invariant(job.task == nil)
}

// Whether nothing's made on the pool. WebAssembly has no other thread. And in a simulated test, which of two calls on the pool ended first would be the
// system's to say.
@(private)
without_pool :: #force_inline proc "contextless" () -> bool {
	when core.SIM do if sim.on do return true
	return WASI
}

@(export)
sl_blocking :: proc "c" (run: proc "c" (rawptr), arg: rawptr) {
	if without_pool() {
		// It holds everything up, and the others get their turn after, as they would have had meanwhile.
		run(arg)
		sl_yield()
		return
	}
	pool_park(run, arg)
	cancel_due()
}

// Whether nothing else on this thread could be waiting for it to come back, so a call that blocks holds up no one. A worker is never alone, as what it's given
// comes from other threads.
@(private)
alone :: proc "contextless" () -> bool {
	s := &scheduler
	if s.run_head != nil || core.sl_worker_thread do return false
	return s.sleepers == 0 && s.fd_waiters == 0 && s.pool_pending == 0 && s.shared_waiters == 0
}

// A file system call is quick and needs little stack, so when nothing on this thread could be held up by it, it's cheaper to make it here than to hand it
// across. Given no function, it's asked whether one would go to the pool, and answers in the `bool` at `arg`.
@(export)
sl_blocking_fs :: proc "c" (run: proc "c" (rawptr), arg: rawptr) {
	when core.SIM do if sim.on {
		// Never tried where it is: whether the kernel had a file in memory would decide who runs next. Otherwise as any call on the pool is in one.
		if run != nil do sl_blocking(run, arg)
		else do (^bool)(arg)^ = false
		return
	}
	held := current_task.held > 0
	here := alone() && !held
	if run != nil {
		if here do run(arg)
		else do sl_blocking(run, arg)
		return
	}
	// A call made here without the pool is still somewhere a cancelled task stops. On the pool it also let every other task run, each time, so a task that
	// reads one file after another mustn't now keep them waiting: it gives way every few calls (some tens of microseconds) while another can run, and when the
	// reactor's due a look. Not where giving way is a panic; the pool is left to say that.
	elsewhere := !here && !held
	(^bool)(arg)^ = elsewhere
	if !elsewhere do return
	turn_over := false
	if scheduler.run_head != nil {
		scheduler.fs_here += 1
		turn_over = scheduler.fs_here % 8 == 0
	}
	if turn_over || poll_due() do sl_yield()
	else do cancel_due()
}

// On the pool, with nothing waiting for it. `run` has `arg` from here on.
@(export)
sl_blocking_detached :: proc "c" (run: proc "c" (rawptr), arg: rawptr) {
	when WASI {
		run(arg)
	} else {
		pool_start()
		job := (^Pool_Job)(libc.malloc(size_of(Pool_Job)))
		if job == nil do libc.abort()
		job^ = {run = run, arg = arg}
		pool_add(job)
	}
}

// What the job of `sl_blocking_until` and the task that's waiting share by a count, as whichever is last frees it. The job only touches its own end of a pipe,
// so nothing about a task that's gone can go wrong.
@(private = "file")
Leavable :: struct {
	run, drop: proc "c" (rawptr),
	arg:       rawptr,
	tell:      libc.FD,
	refs:      i32, // atomic
}

@(private = "file")
leavable_release :: proc "contextless" (l: ^Leavable) {
	if intrinsics.atomic_sub_explicit(&l.refs, 1, .Acq_Rel) != 1 do return
	if l.drop != nil do l.drop(l.arg)
	libc.free(l)
}

@(private = "file")
leavable_run :: proc "c" (arg: rawptr) {
	l := (^Leavable)(arg)
	l.run(l.arg)
	// If nobody's reading any more, that's an error nobody needs to hear about. The pool's threads have every signal blocked, so it can't be SIGPIPE either.
	told: u8
	libc.write(l.tell, &told, 1)
	libc.close(l.tell)
	leavable_release(l)
}

// Runs `run` on the pool and waits for it until `deadline`, if that isn't 0, or until this task is stopped. If it's left before it's done, it goes on, and
// `drop` lets go of `arg` after it. Otherwise `arg` is the caller's again. `failed` is that it couldn't be started.
@(export)
sl_blocking_until :: proc "c" (run, drop: proc "c" (rawptr), arg: rawptr, deadline: u64, failed: ^bool) -> (waited: abi.Fd_Wait) {
	failed^ = false
	when WASI {
		run(arg)
		return .Ready
	} else {
		ends: [2]libc.FD = ---
		l := (^Leavable)(libc.malloc(size_of(Leavable)))
		if l == nil || libc.pipe(&ends) != .OK {
			libc.free(l)
			failed^ = true
			return .Ready
		}
		for end in ends do libc.fcntl(end, .SETFD, i32(libc.FD_CLOEXEC))
		hears, tells := ends[0], ends[1]
		libc.fcntl(hears, .SETFL, libc.fcntl(hears, .GETFL) | transmute(i32)libc.O_Flags{.NONBLOCK})
		l^ = {run, drop, arg, tells, 2}
		sl_fd_register(i32(hears))
		sl_blocking_detached(leavable_run, l)
		told: u8
		for libc.read(hears, &told, 1) < 0 {
			waited = sl_fd_wait(i32(hears), false, deadline)
			if waited != .Ready do break
		}
		sl_fd_forget(i32(hears))
		libc.close(hears)
		if waited == .Ready do l.drop = nil // it's finished with `arg`
		leavable_release(l)
		return
	}
}
