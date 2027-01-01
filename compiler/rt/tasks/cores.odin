package tasks

import "base:intrinsics"
import "core:sync"

import "../abi"
import "../core"
import "../libc"

// Work on other cores: `parallelMap`, `s.parallel`, and `s.spawn` with `on:`.
//
// A worker is a thread with a scheduler of its own. It's started when there's something for it that the others have no time for, and is there for good. Tasks
// don't move between threads, and no thread touches another's. What one has for another goes in that one's inbox, as a message.

@(private = "file")
workers: [WORKERS_MOST]Worker
@(private = "file")
worker_count: int // under the pool's lock

// The program's first thread, which is core 0 to `s.parallel(task, core:)`, and takes what's given it as a worker does, though nothing's given it unless it's
// named. Its `scheduler` is set under the pool's lock by the first thing it sends to another core, which comes before anything there can name it.
@(private = "file")
first_core: Worker

@(private = "file", thread_local = "localexec")
this_core: i64 // 0 on the first thread, and a worker's place in `workers` plus 1

// `Task.core()`.
@(export)
sl_task_core :: proc "c" () -> i64 {
	return this_core
}

// How many workers there can be: as many as the CPUs this process may use.
@(export)
sl_usable_cpus :: proc "c" () -> i64 {
	return min(core.sl_cpus(), WORKERS_MOST)
}

// In a forked child, which has only the thread that forked.
@(private)
workers_forget :: proc "contextless" () {
	workers = {}
	first_core = {}
	worker_count = 0
	pool.worker_ready = {}
}

// From here on the first thread can be given work, in a scope of its own as a worker's is.
@(private)
first_core_begins :: proc "contextless" () {
	if core.sl_worker_thread || first_core.scheduler != nil do return
	own_scope()
	if sync.guard(&pool.lock) do first_core.scheduler = &scheduler
}

// What's on a worker's own stack never runs again once it's switched away from, as nothing makes it runnable. It's only somewhere to start from.
@(private = "file")
worker_thread :: proc "c" (arg: rawptr) -> rawptr {
	w := (^Worker)(arg)
	current_task = &scheduler.own
	core.sl_worker_thread = true
	this_core = i64(worker_place(w)) + 1
	own_scope()
	core.sl_counts_share()
	signals_init()
	wake_listen()
	if sync.guard(&pool.lock) {
		w.scheduler = &scheduler
		sync.atomic_cond_broadcast(&pool.worker_ready)
	}
	for do schedule()
}

// Under the pool's lock: starts workers until there are `wanted`, and waits until each of those can be sent something. The lock is let go of meanwhile, so
// there can be more of them afterwards, and another thread can come across one that isn't ready yet.
@(private = "file")
workers_ensure :: proc "contextless" (wanted: int) {
	if worker_count < wanted {
		when WASI {
			die("WebAssembly has no threads for other cores, so `parallel` and `parallelMap` can't run there yet")
		} else {
			// They take no signals but the ones a fault raises, which come to the thread that caused them and can't be put off.
			blocked, previous: libc.sigset_t
			libc.sigfillset(&blocked)
			for fault in ([?]libc.Signal{.SIGSEGV, .SIGBUS, .SIGFPE, .SIGILL}) do libc.sigdelset(&blocked, fault)
			libc.pthread_sigmask(.SETMASK, &blocked, &previous)
			for worker_count < wanted {
				thread: libc.pthread_t
				if libc.pthread_create(&thread, nil, worker_thread, &workers[worker_count]) != .NONE do die("can't start a thread for another core")
				libc.pthread_detach(thread)
				worker_count += 1
			}
			libc.pthread_sigmask(.SETMASK, &previous, nil)
		}
	}
	for &w in workers[:wanted] {
		for w.scheduler == nil do sync.atomic_cond_wait(&pool.worker_ready, &pool.lock)
	}
}

@(private = "file")
worker_place :: proc "contextless" (w: ^Worker) -> int {
	return intrinsics.ptr_sub(w, &workers[0])
}

// Under the pool's lock: the worker with the least to do among those not `chosen` yet, or nil if there's none. One that's still starting has nothing to do, and
// nowhere to be sent anything.
@(private = "file")
least_loaded :: proc "contextless" (chosen: []bool = nil) -> (best: ^Worker, least: i32) {
	for &w, i in workers[:worker_count] {
		if w.scheduler == nil || chosen != nil && chosen[i] do continue
		load := intrinsics.atomic_load_explicit(&w.load, .Relaxed)
		if best == nil || load < least do best, least = &w, load
	}
	return
}

// Under the pool's lock. A new thread only if everything there is has something to do, and there's a CPU for it.
@(private = "file")
least_busy :: proc "contextless" (cpus: int) -> ^Worker {
	best, load := least_loaded()
	if best != nil && (load == 0 || worker_count >= cpus) do return best
	workers_ensure(min(worker_count + 1, cpus))
	best, _ = least_loaded()
	return best
}

// Messages.

// For `to`, which hears of it once it's woken. From the exchange on, the message is `to`'s.
@(private = "file")
inbox_add :: proc "contextless" (to: ^Scheduler, what: Given) {
	m := &core.space(Message, 1)[0]
	m.what = what
	head := intrinsics.atomic_load_explicit(&to.inbox, .Relaxed)
	for added := false; !added; {
		m.next = head
		head, added = intrinsics.atomic_compare_exchange_weak(&to.inbox, head, m)
	}
}

@(private)
post :: proc "contextless" (to: ^Scheduler, what: Given) {
	inbox_add(to, what)
	scheduler_wake(to)
}

// Takes what other threads have sent this one, in the order they sent it.
@(private)
start_given :: proc "contextless" (first: ^Message) {
	for next := first; next != nil; {
		m := next
		next = m.next
		switch what in m.what {
		case Start_Run:
			start(run_items, what.run, what.run.place)
		case Start_Remote:
			start(run_remote, what.remote, what.remote.place)
		case Cancel_Remote:
			// It may have finished since this was sent, which leaves nothing to do.
			if t := what.remote.task; t != nil {
				t.cancelled = true
				interrupt_task(t)
			}
			remote_release(what.remote)
		case Remote_Done:
			remote_done(what.remote)
		case Fire_Cancel:
			cancel_deliver(what.cancel)
		case Wake_Task:
			make_runnable(what.task)
		case Wake_Fd:
			fd_wake_parked(what.fd, what.write, what.epoch)
		}
		libc.free(m)
	}

	// What another thread gave this one, as a task of its own.
	start :: proc "contextless" (run: proc "c" (rawptr), arg: rawptr, place: cstring) {
		t := task_new(&scheduler.worker_scope)
		if t == nil do die("can't map a stack for a task on another core")
		// Whoever happened to be running when it arrived has nothing to do with it.
		core.release(t.locals)
		t.locals = nil
		t.run, t.run_arg, t.place = run, arg, place
		scheduler.jobs += 1
	}
}

// `parallelMap`.

GRAB_MORE_BELOW :: 50_000 // in nanoseconds
GRAB_LESS_ABOVE :: 1_000_000

// The task a worker has for a `Run`. It takes the next items when it's done with the last ones.
@(private = "file")
run_items :: proc "c" (arg: rawptr) {
	r := (^Run)(arg)
	if r.locals != nil {
		core.retain(r.locals)
		sl_task_set_locals(r.locals)
	}
	// Items that take next to nothing would spend all their time fighting over the counter and the counts of what they share, so while they're quick, it takes
	// more at a time. Items that take a while are still taken one at a time, so one slow item can't hold up others behind it.
	grab: i64 = 1
	for {
		from := intrinsics.atomic_add_explicit(&r.next, grab, .Relaxed)
		if from >= r.count do break
		to := grab < r.count - from ? from + grab : r.count
		began := sl_now_ns()
		closure_run_range(r.body, from, to)
		took := sl_now_ns() - began
		if took < GRAB_MORE_BELOW && grab < r.most do grab *= 2
		else if took > GRAB_LESS_ABOVE && grab > 1 do grab /= 2
		if intrinsics.expect(sl_unwinding != .None, false) {
			if sl_unwinding == .Panic {
				why := sl_take_panic()
				// It has no other holder, so it moves. The first is the one that comes out.
				if _, first := intrinsics.atomic_compare_exchange_strong(&r.panic, nil, why); !first do core.release(why)
			}
			sl_unwinding = .None
			intrinsics.atomic_store_explicit(&r.next, r.count, .Relaxed)
			break
		}
	}
	sl_task_set_locals(nil)
	intrinsics.atomic_sub_explicit(&workers[this_core - 1].load, 1, .Relaxed)
	scheduler.jobs -= 1
	// The last one out says so, and after that `r` is gone, as it's on the waiting task's stack.
	if intrinsics.atomic_sub_explicit(&r.active, 1, .Acq_Rel) == 1 do done_push(r.done.home, &r.done)
}

// Calls `body` with ranges that together cover every number below `count`, a few at once on other cores, at most `limit` if it's above 0, and returns when all
// have finished. What it reaches is marked as shared on the way. A panic in one stops those not yet started, and comes out here.
@(export)
sl_parallel_for :: proc "c" (body: ^abi.Closure, count, limit: i64) {
	if count <= 0 || cancel_due() do return
	signals_init()
	wake_listen()
	locals, crossed := cross(body)
	if !crossed do return

	wanted := sl_usable_cpus()
	if limit > 0 do wanted = min(wanted, limit)
	wanted = min(wanted, count)

	// On this stack, which stays put while the task is parked.
	t := current_task
	run := Run {
		body   = body,
		locals = locals,
		place  = core.sl_where,
		count  = count,
		most   = count / (wanted * 4) + 1,
		active = i32(wanted),
		done   = {task = t, home = &scheduler},
	}
	t.wait = .Blocking
	scheduler.pool_pending += 1
	if sync.guard(&pool.lock) {
		chosen: [WORKERS_MOST]bool
		told: [WORKERS_MOST]^Scheduler = ---
		workers_ensure(int(wanted))
		for &to in told[:wanted] {
			w, _ := least_loaded(chosen[:])
			chosen[worker_place(w)] = true
			intrinsics.atomic_add_explicit(&w.load, 1, .Relaxed)
			to = w.scheduler
			inbox_add(to, Start_Run{&run})
		}
		for to in told[:wanted] do scheduler_wake(to)
	}
	schedule()
	core.invariant(run.done.task == nil) // the workers have `run`, which is on this stack, until the last of them says it's done
	core.release(locals)

	if panic := intrinsics.atomic_load(&run.panic); panic != nil do unwind_with(panic)
	cancel_due()
}

// `s.parallel`, and `s.spawn` with `on:`.

@(private = "file")
remote_release :: proc "contextless" (r: ^Remote) {
	if intrinsics.atomic_sub_explicit(&r.refs, 1, .Acq_Rel) == 1 do libc.free(r)
}

@(private)
remote_cancel :: proc "contextless" (r: ^Remote) {
	if intrinsics.atomic_exchange(&r.cancel, true) do return
	intrinsics.atomic_add_explicit(&r.refs, 1, .Relaxed)
	post(r.worker.scheduler, Cancel_Remote{r})
}

// The task on the worker. It lets go of what it was given before it says it's done. That's what holds the slot its result went in, and whoever's waiting has an
// ordinary hold on the result from then on, which nothing on this thread may touch.
@(private = "file")
run_remote :: proc "c" (arg: rawptr) {
	r := (^Remote)(arg)
	// A cancel that came while it waited for its turn found no task to tell. From here on one finds this. It runs up to its first blocking point, as any task
	// does.
	r.task = current_task
	if intrinsics.atomic_load(&r.cancel) do current_task.cancelled = true
	if r.locals != nil do sl_task_set_locals(r.locals)
	closure_run(r.body)
	if sl_unwinding == .Panic do r.panic = sl_take_panic()
	sl_unwinding = .None
	core.release(r.body)
	sl_task_set_locals(nil)
	r.task = nil
	scheduler.jobs -= 1
	intrinsics.atomic_sub_explicit(&r.worker.load, 1, .Relaxed)
	post(r.home, Remote_Done{r})
}

// On the home thread, where the task that `r` stands for has finished.
@(private = "file")
remote_done :: proc "contextless" (r: ^Remote) {
	s := r.scope
	if r.scope_prev != nil do r.scope_prev.scope_next = r.scope_next
	else do s.remotes = r.scope_next
	if r.scope_next != nil do r.scope_next.scope_prev = r.scope_prev
	core.invariant(!s.ended && s.active > 0 && r.home == &scheduler) // as in `task_finish`, and it's the thread that started it that's hearing
	s.active -= 1
	scheduler.pool_pending -= 1
	running := r.running
	running.finished = true
	for running.waiters.receivers != nil do wake_one(&running.waiters, .Receiving)
	core.release(running)
	if r.panic != nil do scope_took_panic(s, r.panic)
	if s.active == 0 && s.owner.wait == .Join && s.owner.joining == s do make_runnable(s.owner)
	remote_release(r) // the message's
	remote_release(r) // the scope's
}

// What sending `body` to another core does first: marks it as shared, with all it reaches, holds this task's `TaskLocal` frames for it, and says something has
// crossed. False after starting a panic, and `body` is still the caller's.
@(private = "file")
cross :: proc "contextless" (body: ^abi.Closure) -> (locals: ^abi.Object, crossed: bool) {
	share(body, false) or_return
	locals = locals_for_core(share, share_quietly) or_return
	crossing_began()
	return locals, true
}

// `body`, which it takes, as a task of `s` that's about to go to another core. Its `running` has a hold for the caller.
@(private = "file")
remote_new :: proc "contextless" (s: ^Scope, body: ^abi.Closure, locals: ^abi.Object) -> ^Remote {
	running := (^Running)(core.sl_alloc(size_of(Running), running_drop))
	core.retain(running) // one hold is let go of when it's finished, and the other is the caller's
	r := &core.space(Remote, 1)[0]
	r^ = {
		body       = body,
		locals     = locals,
		place      = core.sl_where,
		home       = &scheduler,
		scope      = s,
		running    = running,
		scope_next = s.remotes,
		cancel     = s.cancelled,
		refs       = 2, // the scope's, and the worker's, which is passed on to the message that says it's done
	}
	if s.remotes != nil do s.remotes.scope_prev = r
	s.remotes = r
	s.active += 1
	scheduler.pool_pending += 1
	return r
}

// Under the pool's lock.
@(private = "file")
remote_give :: proc "contextless" (r: ^Remote, w: ^Worker) {
	r.worker = w
	intrinsics.atomic_add_explicit(&w.load, 1, .Relaxed)
	post(w.scheduler, Start_Remote{r})
}

@(private = "file")
ENDED: cstring : "this scope has already ended"

// Lets go of `body`, which isn't going anywhere, and starts a panic.
@(private = "file", cold)
refuse :: #force_no_inline proc "contextless" (body: ^abi.Closure, why: cstring) {
	core.release(body)
	sl_panic_soft(core.sl_where, why)
}

// Starts `body`, which it takes, in `s` on another core: number `on`, as `sl_task_core` counts them, or the least busy worker if that's -1. Gives what
// `sl_parallel_wait` waits on, which stays on this thread, or nil after starting a panic.
@(export)
sl_parallel_start :: proc "c" (s: ^Scope, body: ^abi.Closure, on: i64) -> ^Running {
	if s.ended {
		refuse(body, ENDED)
		return nil
	}
	cpus := sl_usable_cpus()
	if on < -1 || on > cpus {
		why: [160]u8 = ---
		libc.snprintf(raw_data(why[:]), len(why), "there's no core %lld: 0 is the program's first thread, and the others are 1 to %lld", on, cpus)
		refuse(body, cstring(raw_data(why[:])))
		return nil
	}
	signals_init()
	wake_listen()
	locals, crossed := cross(body)
	if !crossed {
		core.release(body)
		return nil
	}
	r := remote_new(s, body, locals)
	running := r.running
	if sync.guard(&pool.lock) {
		if on > 0 do workers_ensure(int(on))
		remote_give(r, on > 0 ? &workers[on - 1] : on == 0 && first_core.scheduler != nil ? &first_core : least_busy(int(cpus)))
	}
	return running
}

// One that's running something already, or nil. Until something has crossed, no core but this one is.
@(private = "file")
running_core :: proc "contextless" (on: i64) -> ^Worker {
	if on < 0 || intrinsics.atomic_load_explicit(&core.sl_share_loudly, .Relaxed) == nil do return nil
	sync.guard(&pool.lock)
	if on > i64(worker_count) do return nil
	w := on == 0 ? &first_core : &workers[on - 1]
	return w.scheduler != nil ? w : nil
}

// `s.spawn(task, on: core)`: starts `body`, which it takes, in `s` on a core that's this one or is running already, as something has been sent to it or from
// it. So a program that never sends anything anywhere doesn't link what starts a core. On this core it's `sl_scope_spawn`.
@(export)
sl_spawn_on :: proc "c" (s: ^Scope, body: ^abi.Closure, on: i64) {
	if on == this_core {
		sl_scope_spawn(s, body)
		return
	}
	if s.ended {
		refuse(body, ENDED)
		return
	}
	w := running_core(on)
	if w == nil {
		why: [240]u8 = ---
		libc.snprintf(
			raw_data(why[:]), len(why),
			"core %lld isn't running anything of this program's, so `spawn` with `on:` can't start one. `s.parallel(task, core: %lld)` starts it", on, on,
		)
		refuse(body, cstring(raw_data(why[:])))
		return
	}
	wake_listen()
	locals: ^abi.Object
	crossed := share_if_crossed(body, false)
	if crossed do locals, crossed = locals_for_core(share_if_crossed, intrinsics.atomic_load_explicit(&core.sl_share_quietly, .Relaxed))
	if !crossed {
		core.release(body)
		return
	}
	before_crossing()
	r := remote_new(s, body, locals)
	core.release(r.running) // nothing waits on it here
	if sync.guard(&pool.lock) do remote_give(r, w)
}

// Until it's finished, or this task is stopped.
@(export)
sl_parallel_wait :: proc "c" (running: ^Running) {
	for !running.finished && !cancel_due() do channel_wait(&running.waiters, .Receiving)
	cancel_due() // it can have finished by panicking, which stops this task too
}

// Calls a closure the program made. A program compiled for wasm32 makes its functions take and give 8-byte words, and WebAssembly checks that a call and what
// it calls agree.
@(private)
closure_run :: #force_inline proc "contextless" (f: ^abi.Closure) {
	when ODIN_ARCH == .wasm32 do (proc "c" (u64) -> u64)(f.fn.value)(u64(uintptr(f)))
	else do (proc "c" (^abi.Closure) -> abi.Unit)(f.fn.value)(f)
}

@(private)
closure_run_range :: #force_inline proc "contextless" (f: ^abi.Closure, from, to: i64) {
	when ODIN_ARCH == .wasm32 do (proc "c" (u64, i64, i64) -> u64)(f.fn.value)(u64(uintptr(f)), from, to)
	else do (proc "c" (^abi.Closure, i64, i64) -> abi.Unit)(f.fn.value)(f, from, to)
}
