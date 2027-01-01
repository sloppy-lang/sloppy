package tasks

import "base:intrinsics"

import "../abi"
import "../core"
import "../libc"

// Whose turn it is: the queue of tasks that can run, the switch from one to the next, and what's done when none can.

@(private)
MILLISECOND :: u64(1_000_000)

@(private = "file")
LOOK_EVERY :: 1 * MILLISECOND // how long tasks that keep running can hold off looking at timers and sockets, however long each takes between parks

// For a program with tasks, before anything else in its `main`. A thread variable can't start with an address in it, and what's set here is how the rest of the
// runtime reaches the scheduler without every program having one.
@(export)
sl_tasks_use :: proc "c" () {
	current_task = &scheduler.own
	core.sl_panic_soft_hook = sl_panic_soft
	core.sl_frame_tasks_hook = frame_tasks
	core.sl_fd_io_hook = fd_io
}

// At the end of a program or test: frees what the main task holds, and says whether it's panicking.
@(export)
sl_tasks_finish :: proc "c" () -> bool {
	panicked := sl_unwinding == .Panic
	own := &scheduler.own
	core.release(own.panic)
	own.panic = nil
	sl_unwinding = .None
	own.cancelled = false
	own.interrupted = 0
	return panicked
}

@(export)
sl_now_ns :: proc "c" () -> u64 {
	when core.SIM do if sim.on do return sim.now
	return clock(.MONOTONIC)
}

@(private)
clock :: proc "contextless" (which: libc.Clock) -> u64 {
	now: libc.timespec = ---
	libc.clock_gettime(which, &now)
	return u64(now.tv_sec) * 1_000_000_000 + u64(now.tv_nsec)
}

// That long from now, on `sl_now_ns`'s clock. A huge number of milliseconds is a long time, rather than a time that wraps around into the past.
@(export)
sl_deadline_ns :: proc "c" (ns: i64) -> u64 {
	now, wait := sl_now_ns(), u64(max(ns, 0))
	return wait > max(u64) - now ? max(u64) : now + wait
}

// Whether the reactor's due a look, which every turn asks. Linux's coarse clock is the time at the kernel's last tick, read in 3 ns where the exact one takes
// 16, and a switch takes about 25 all told. So a look can come a tick late: 1 ms at the usual HZ=1000, and 4 ms at 250.
@(private)
coarse_now :: proc "contextless" () -> u64 {
	when ODIN_OS == .Linux do return clock(libc.CLOCK_MONOTONIC_COARSE)
	else do return sl_now_ns()
}

@(private)
poll_due :: proc "contextless" () -> bool {
	return coarse_now() >= scheduler.next_poll
}

@(private)
die :: proc "contextless" (message: cstring) -> ! {
	libc.fflush(libc.stdout)
	libc.fprintf(libc.stderr, "sloppy: %s\n", message)
	if core.sl_before_quick_exit != nil do core.sl_before_quick_exit()
	libc._exit(101)
}

@(private)
make_runnable :: proc "contextless" (t: ^Task) {
	// Anything still able to reach a finished task, such as a timer or a list it was never taken off, would run it on a stack that's been given away. And a
	// thread only ever queues its own. A finished task is left marked as runnable, so this is only looked at on the way out below, and a wake that's wanted
	// pays nothing for it.
	core.invariant(!t.runnable || !t.finished)
	core.invariant_slow(t.home == nil || t.home == &scheduler)
	if t.runnable do return
	core.invariant_slow((scheduler.run_head == nil) == (scheduler.run_tail == nil) && (scheduler.run_tail == nil || scheduler.run_tail.run_next == nil))
	t.runnable = true
	t.wait = .Nothing
	t.run_next = nil
	if scheduler.run_tail != nil do scheduler.run_tail.run_next = t
	else do scheduler.run_head = t
	scheduler.run_tail = t
}

// A finished task's stack can't be given back until we're off it, so whoever runs next does that.
@(private)
reap_finished :: proc "contextless" () {
	for scheduler.finished != nil {
		done := scheduler.finished
		scheduler.finished = done.run_next
		// That would be the stack this is running on. Not in a release build, as this is part of every switch, and the check made the switch a call.
		core.invariant_slow(done != current_task)
		stack_put(done.stack)
		when core.THREAD_SANITIZER do __tsan_destroy_fiber(done.fiber)
		when !core.ADDRESS_SANITIZER { // which goes on seeing a use after free
			if scheduler.free_task_count < STACKS_KEPT {
				done.run_next = scheduler.free_tasks
				scheduler.free_tasks = done
				scheduler.free_task_count += 1
				continue
			}
		}
		libc.free(done)
	}
}

// AddressSanitizer may keep a procedure's variables on a stack of its own, for a use of one after it returned. It frees a finishing task's as soon as it's told
// of the switch, so nothing of this one's may be there.
@(private, no_sanitize_address)
switch_to :: proc "contextless" (next: ^Task, finishing: bool) {
	self := current_task
	// The other side of what `make_runnable` let onto the queue: it's still a task that can run, it isn't the one giving way, and it was woken, not left marked
	// as waiting for something that could wake it a second time.
	core.invariant_slow(next != self && !next.finished && next.wait == .Nothing && next.sp != nil)
	self.unwinding = sl_unwinding
	sl_unwinding = next.unwinding
	current_task = next
	intrinsics.atomic_store_explicit(&scheduler.running_place, next.place, .Relaxed)
	when core.ADDRESS_SANITIZER do __sanitizer_start_switch_fiber(finishing ? nil : &self.fake_stack, next.stack_bottom, next.stack_room)
	when core.THREAD_SANITIZER {
		if self.fiber == nil do self.fiber = __tsan_get_current_fiber()
		__tsan_switch_to_fiber(next.fiber, 0)
	}
	switch_stacks(&self.sp, next.sp)
	when core.ADDRESS_SANITIZER do __sanitizer_finish_switch_fiber(self.fake_stack, nil, nil)
	reap_finished()
}

// Something's `drop` waits, and only that task is in it. What another lets go of meanwhile goes there and then, as what the first waits for can be just that.
@(private = "file", cold)
schedule_in_drop :: #force_no_inline proc "contextless" () {
	t := current_task
	core.sl_draining = false
	t.shield += 1 // a cancel mustn't wake it, as `cancel_due` says there's none, and it would take what it waits for to be there
	schedule()
	t.shield -= 1
	core.sl_draining = true
}

// Runs the next task. Comes back when this one is resumed, and never if `finishing`.
@(private)
schedule :: proc "contextless" (finishing := false) {
	if intrinsics.expect(core.sl_draining, false) {
		schedule_in_drop()
		return
	}
	self := current_task
	turns := intrinsics.atomic_load_explicit(&scheduler.turns, .Relaxed)
	intrinsics.atomic_store_explicit(&scheduler.turns, turns + 1, .Relaxed)
	when core.SIM do if sim.on {
		sim_schedule_next(finishing)
		return
	}
	for {
		// Tasks that keep yielding mustn't starve timers and sockets, however long each takes and however few there are.
		if poll_due() do poll_reactor(false)
		if next := scheduler.run_head; next != nil {
			// Here and not only in the switch, as it can be this task's own turn again. What parks checks the first of these for itself in every build, as it's
			// cheaper there than once a switch.
			core.invariant_slow(next.wait == .Nothing && next.runnable && (next.run_next != nil || scheduler.run_tail == next))
			scheduler.run_head = next.run_next
			if scheduler.run_head == nil do scheduler.run_tail = nil
			next.runnable = false
			if next != self do switch_to(next, finishing)
			return
		}
		// These say whether anything's still coming. One that went below zero would never read as zero again, and a stuck program would wait for good instead
		// of saying so.
		core.invariant(scheduler.sleepers | scheduler.fd_waiters | scheduler.pool_pending | scheduler.shared_waiters | scheduler.jobs >= 0)
		if !anything_coming() do die("deadlock: every task is waiting, and nothing can wake them")
		poll_reactor(true)
	}
}

@(private = "file")
anything_coming :: proc "contextless" () -> bool {
	if scheduler.sleepers != 0 || scheduler.fd_waiters != 0 || scheduler.pool_pending != 0 || scheduler.shared_waiters != 0 do return true
	// A worker with nothing given to it is only waiting to be given something.
	return core.sl_worker_thread ? scheduler.jobs == 0 : stop_waiters.receivers != nil
}

// Wakes whoever is due, and if `block`, waits until someone is.
@(private)
poll_reactor :: proc "contextless" (block: bool) {
	reactor_init()
	now := sl_now_ns()
	fire_timers(now)
	if scheduler.deadlines != nil && now >= scheduler.next_sweep do sweep_deadlines(now)

	timeout: i64 = 0
	idle: i64 = -1 // how long until something that's only done here wants another look
	if block && scheduler.run_head == nil do idle = core.sl_idle(run_on_own_task)
	if block && scheduler.run_head == nil do idle = sooner(idle, stacks_idle(now))
	if scheduler.pool_pending > 0 do idle = sooner(idle, pool_look())
	if block && scheduler.run_head == nil {
		timeout = sooner(soonest(now), idle)
		// Nothing to do for now, maybe for a long time, so whoever's on the other end of a pipe gets what's been printed, such as a server's port. Printing
		// pays nothing for this.
		if (core.sl_worker_thread ? core.sl_worker_printed : stdout_waiting()) && can_write(libc.STDOUT_FILENO) {
			libc.fflush(libc.stdout)
			core.sl_worker_printed = false
		}
	}

	reactor_wait(timeout)
	deliver_stop()
	if timeout != 0 {
		now = sl_now_ns()
		fire_timers(now)
		if scheduler.deadlines != nil && now >= scheduler.next_sweep do sweep_deadlines(now)
	}
	scheduler.next_poll = now + LOOK_EVERY
}

// How many milliseconds until the first timer or sweep is due, or -1 with neither. Rounded up, so waiting for it can't spin in the last one.
@(private)
soonest :: proc "contextless" (now: u64) -> i64 {
	at := scheduler.timer_count > 0 ? scheduler.timers[0].deadline : 0
	if scheduler.deadlines != nil && (at == 0 || scheduler.next_sweep < at) do at = scheduler.next_sweep
	if at == 0 do return -1
	return at > now ? i64((at - now) / MILLISECOND + 1) : 0
}

// The shorter of two waits, of which -1 is one with no end.
@(private)
sooner :: proc "contextless" (a, b: i64) -> i64 {
	if a < 0 do return b
	return b < 0 ? a : min(a, b)
}

@(private)
can_write :: proc "contextless" (fd: libc.FD) -> bool {
	when ODIN_OS == .Darwin {
		// `poll` on macOS isn't reliable about terminals, and this is only ever stdout or stderr, so it's under FD_SETSIZE.
		writable: libc.fd_set
		libc.FD_ZERO(&writable)
		libc.FD_SET(fd, &writable)
		now: libc.timeval
		return libc.select(i32(fd) + 1, nil, &writable, nil, &now) == 1
	} else {
		asked := libc.pollfd{fd, {.OUT}, {}}
		return libc.poll(&asked, 1, 0) == 1 && asked.revents == {.OUT}
	}
}

@(private = "file")
stdout_waiting :: proc "contextless" () -> bool {
	when ODIN_OS == .Darwin {
		File :: struct { // the start of its FILE
			at:     [^]u8,
			counts: [2]i32,
			flags:  [2]i16,
			buffer: [^]u8,
		}
		out := (^File)(libc.stdout)
		return uintptr(out.at) > uintptr(out.buffer)
	} else {
		return libc.__fpending(libc.stdout) > 0
	}
}

// The scope of what this thread's scheduler starts for itself, which nothing waits for.
@(private)
own_scope :: proc "contextless" () -> ^Scope {
	scheduler.worker_scope.refs = 1
	scheduler.worker_scope.flags = {.Immortal}
	scheduler.worker_scope.owner = &scheduler.own
	return &scheduler.worker_scope
}

// For `sl_idle`. It's called on the stack of a task that has already said what it's waiting for, or that has finished, so it can't wait for anything else.
@(private = "file")
run_on_own_task :: proc "c" (f: proc "c" (rawptr), arg: rawptr) -> bool {
	t := task_new(own_scope())
	if t == nil do return false
	// Whoever happened to be parking has nothing to do with it.
	core.release(t.locals)
	t.locals = nil
	t.run = f
	t.run_arg = arg
	return true
}

@(export)
sl_yield :: proc "c" () {
	if cancel_due() do return
	make_runnable(current_task)
	schedule()
	cancel_due()
}

@(export)
sl_sleep_ns :: proc "c" (ns: i64) {
	if cancel_due() do return
	if ns <= 0 {
		sl_yield()
		return
	}
	t := current_task
	timer_start(t, ns)
	t.wait = .Sleep
	// One that parks while it's still queued from an earlier wake comes straight back, with whatever it was waiting for still able to wake it out of something
	// else.
	core.invariant(!t.runnable)
	schedule()
	cancel_due()
}

// How long tasks get each time a frame loop on this thread asks: a quarter of a frame at 60 Hz, so a producer that keeps going can't hold off the next frame.
@(private = "file")
FRAME_TASKS :: 4 * MILLISECOND

// For a frame loop on this thread, such as Gooey's. Whatever can run does, for FRAME_TASKS at most. The loop learns whether anything ran, how long until a
// timer is due, and the reactor's descriptor. That's readable while something on it is ready, so a thread of the loop's own can watch it while the loop waits
// for input. A replay's clock is its frames while tasks run in real time, so it asks for `wait_ms` first, which is only waited if a task is waiting on
// something. -1 means this task is unwinding.
//
// In a replay, what's on the blocking pool is file system work, which takes almost no time and can't say how far it's got. So it's waited for, and so is what
// the tasks it wakes do next, as when Gooey waits for a directory it's listing. That makes a picture of what a task found on disk exact.
@(private)
frame_tasks :: proc "c" (wait_ms: i64, due_ms: ^i64, reactor: ^i32) -> i32 {
	reactor_init()
	// The watchdog is only woken for a task to run. Gooey's loop comes round once a second with nothing to do, and waking it then would keep it awake for a
	// second of checks each time, so a window with tasks waiting on a socket would never be idle.
	intrinsics.atomic_store(&scheduler.waiting, false)
	reactor^ = i32(scheduler.reactor_fd)
	if wait_ms > 0 && scheduler.run_head == nil && (scheduler.fd_waiters > 0 || scheduler.pool_pending > 0 || scheduler.sleepers > 0) {
		reactor_wait(wait_ms)
		deliver_stop()
	}
	poll_reactor(false)
	if scheduler.run_head != nil do watch_waiting(false)
	ran := false
	for {
		until := sl_now_ns() + FRAME_TASKS
		for scheduler.run_head != nil && sl_unwinding == .None && sl_now_ns() < until {
			ran = true
			sl_yield()
		}
		if wait_ms <= 0 || sl_unwinding != .None || scheduler.pool_pending == 0 do break
		if scheduler.run_head == nil do reactor_wait(100)
		poll_reactor(false)
	}
	watch_waiting(true) // until the frame loop asks again: it waits for input, and draws, on its own
	if sl_unwinding != .None do return -1
	due_ms^ = scheduler.run_head != nil ? 0 : soonest(sl_now_ns())
	if scheduler.pool_pending > 0 do due_ms^ = sooner(due_ms^, pool_look())
	return i32(ran)
}

@(export)
sl_current_task :: proc "c" () -> ^Task {
	return current_task
}

// The HTTP connection a task is answering. http.c sets it when the task opens one and clears it when it closes, so a handler's calls find it without searching.
@(export)
sl_task_answering :: proc "c" (t: ^Task) -> rawptr {
	return t.answering
}

@(export)
sl_task_set_answering :: proc "c" (t: ^Task, connection: rawptr) {
	t.answering = connection
}

// What `TaskLocal` holds for the current task. A spawned task starts with its parent's, and setting it takes over the reference.
@(export)
sl_task_locals :: proc "c" () -> ^abi.Object {
	return current_task.locals
}

@(export)
sl_task_set_locals :: proc "c" (locals: ^abi.Object) {
	t := current_task
	was := t.locals
	t.locals = locals
	core.release(was)
}

// How deep this task is in marshalling something to be shown, after adding `by`.
@(export)
sl_task_shown :: proc "c" (by: i64) -> i64 {
	current_task.shown += by
	return current_task.shown
}
