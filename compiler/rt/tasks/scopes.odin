package tasks

import "../abi"
import "../core"
import "../libc"

// Tasks, and the scopes that wait for them.
//
// A scope ends once all its tasks have. A panic in one cancels the rest and comes out where the scope ends, and a cancel reaches down through whatever a task
// is waiting on.

@(export)
sl_scope_new :: proc "c" () -> ^Scope {
	s := (^Scope)(core.sl_alloc(size_of(Scope), scope_drop))
	s.owner = current_task
	return s
}

@(private)
scope_drop :: proc "c" (o: ^abi.Object) {
	s := (^Scope)(o)
	core.release(s.panic)
	for s.on_end != nil do core.release(next_on_end(s))
}

// What `onEnd` was given last, which is the caller's from then on.
@(private = "file")
next_on_end :: proc "contextless" (s: ^Scope) -> ^abi.Closure {
	e := s.on_end
	s.on_end = e.next
	closure := e.closure
	libc.free(e)
	return closure
}

// Takes the closure, and lends the scope.
@(export)
sl_scope_on_end :: proc "c" (s: ^Scope, f: ^abi.Closure) {
	e := s.left ? nil : (^On_End)(libc.malloc(size_of(On_End)))
	if e == nil {
		core.release(f)
		sl_panic_soft(
			core.sl_where,
			s.ended ? "`onEnd` on a scope that has already ended" : s.left ? "`onEnd` on a scope that is ending" : "no memory for `onEnd`",
		)
		return
	}
	e^ = {s.on_end, f}
	s.on_end = e
}

// Each is run as a `defer` is: while unwinding, with that put aside, and not cut short by a cancel. So one that panics doesn't stop the rest, and which panic
// comes out is what it would be for a `defer`: the owner's own over one here, and one here over one of the scope's tasks. Says whether that left the owner
// panicking, which ends the scope as an early way out does.
@(private = "file")
scope_run_on_end :: proc "contextless" (s: ^Scope) -> bool {
	for s.on_end != nil {
		f := next_on_end(s)
		saved := sl_defer_begin()
		closure_run(f)
		sl_defer_end(saved)
		core.release(f)
	}
	return sl_unwinding == .Panic
}

// Takes the closure, and lends the scope.
@(export)
sl_scope_spawn :: proc "c" (s: ^Scope, task: ^abi.Closure) {
	if s.ended {
		core.release(task)
		sl_panic_soft(core.sl_where, "this scope has already ended")
		return
	}
	t := task_new(s)
	if t == nil {
		core.release(task)
		spawn_failed()
		return
	}
	t.closure = task
	t.place = core.sl_where // the generated code says where `spawn` was called
}

// Out of memory, a server can fail this for every incoming connection, so it says so at most once a second.
@(private = "file", cold)
spawn_failed :: proc "contextless" () {
	WHY :: "can't map a stack for another task"
	@(thread_local = "localexec")
	said_at: u64
	if now := sl_now_ns(); now - said_at >= 1000 * MILLISECOND {
		said_at = now
		report_panic(core.sl_where, WHY)
	}
	unwind_with(copied(WHY))
}

// A task in `s`, ready to run what's put in it, or nil with nothing done if there's no memory for it.
@(private)
task_new :: proc "contextless" (s: ^Scope) -> ^Task {
	signals_init()
	watch_add() // only now can a task here keep another waiting
	stack := stack_get()
	if stack == nil do return nil
	t := task_alloc()
	if t == nil {
		stack_put(stack)
		return nil
	}
	t.stack = stack
	t.scope = s
	t.home = &scheduler // from the start, so `make_runnable` can tell whose it is before it has ever waited on a channel
	t.locals = current_task.locals
	core.retain(t.locals)
	// Even in a cancelled scope it runs, up to its first blocking point: its closure may have been handed something to clean up.
	t.cancelled = s.cancelled
	t.sp = stack_start(stack, task_entry)
	when core.ADDRESS_SANITIZER do t.stack_bottom, t.stack_room = raw_data(usable(stack)), len(usable(stack))
	when core.THREAD_SANITIZER do t.fiber = __tsan_create_fiber(0)
	t.scope_next = s.first
	if s.first != nil do s.first.scope_prev = t
	s.first = t
	s.active += 1
	make_runnable(t)
	return t
}

// A task's node is the one the run queue, waiters' lists and the deadline sweep walk, so one this thread let go of comes back first, zeroed as calloc's would
// be.
@(private = "file")
task_alloc :: proc "contextless" () -> ^Task {
	t := scheduler.free_tasks
	if t == nil do return (^Task)(libc.calloc(1, size_of(Task)))
	scheduler.free_tasks = t.run_next
	scheduler.free_task_count -= 1
	t^ = {}
	return t
}

// What every task starts in, on its own stack.
@(private = "file")
task_entry :: proc "c" () {
	when core.ADDRESS_SANITIZER {
		bottom: rawptr
		room: uint
		__sanitizer_finish_switch_fiber(nil, &bottom, &room)
		// A thread's own task's first switch is always to a new task, since nothing else exists yet.
		own := &scheduler.own
		if own.stack_bottom == nil do own.stack_bottom, own.stack_room = bottom, room
	}
	reap_finished()
	t := current_task
	if t.run != nil {
		t.run(t.run_arg)
	} else {
		closure_run(t.closure)
		core.release(t.closure)
	}
	core.release(t.locals)
	t.locals = nil // it can go on looking for work while it's finishing, and anything it starts then would inherit this
	sl_unwinding = .None
	task_finish(t)
	schedule(finishing = true)
	libc.abort() // a finished task is never resumed
}

@(private = "file")
task_finish :: proc "contextless" (t: ^Task) {
	s := t.scope
	// Its scope is still waiting for it and counts it, and it leaves nothing behind that could wake it: no timer, no place on a channel's list, no deadline on
	// a descriptor.
	core.invariant(!s.ended && s.active > 0)
	core.invariant(t.alarm == nil && t.wait_channel == nil && !t.runnable)
	core.invariant_slow(!t.finished && t.fd_deadline == 0)
	t.finished, t.runnable = true, true // never queued again: it's what `make_runnable` goes by to look at `finished` at all
	if t.scope_prev != nil do t.scope_prev.scope_next = t.scope_next
	else do s.first = t.scope_next
	if t.scope_next != nil do t.scope_next.scope_prev = t.scope_prev
	s.active -= 1
	if t.panic != nil do scope_took_panic(s, t.panic)
	scope_wake_owner(s)
	// Still on its stack, so whoever runs next frees that.
	t.run_next = scheduler.finished
	scheduler.finished = t
}

// Once its last task has finished, if that's what its owner is waiting for.
@(private)
scope_wake_owner :: proc "contextless" (s: ^Scope) {
	if s.active == 0 && awaited(s) do make_runnable(s.owner)
}

// Whether the task that owns it is waiting for it to end.
@(private = "file")
awaited :: proc "contextless" (s: ^Scope) -> bool {
	return s.owner.wait == .Join && s.owner.joining == s
}

// Takes `panic`. Its siblings can't succeed without it, and whoever owns the scope is told when it ends.
@(private)
scope_took_panic :: proc "contextless" (s: ^Scope, panic: ^abi.String) {
	scope_cancel(s)
	if s.panic != nil do core.release(panic)
	else do s.panic = panic
	if awaited(s) || s.interrupted_owner do return
	s.interrupted_owner = true
	s.owner.interrupted += 1
	interrupt_task(s.owner)
}

@(private = "file")
scope_cancel :: proc "contextless" (s: ^Scope) {
	s.cancelled = true
	for t := s.first; t != nil; t = t.scope_next {
		t.cancelled = true
		interrupt_task(t)
	}
	for r := s.remotes; r != nil; r = r.scope_next do remote_cancel(r)
}

// Its tasks, and its owner carries on.
@(export)
sl_scope_cancel :: proc "c" (s: ^Scope) {
	scope_cancel(s)
}

// If a task can be interrupted where it's parked, wakes it to unwind.
@(private)
interrupt_task :: proc "contextless" (t: ^Task) {
	if t.shield > 0 do return
	switch t.wait {
	case .Nothing:
	case .Channel:
		if !channel_unpark(t) do return
		timer_stop(t)
		make_runnable(t)
	case .Sleep:
		timer_stop(t)
		make_runnable(t)
	case .Descriptor:
		fd_wake(t)
	case .Join:
		// It has to keep waiting for its own tasks, which are cancelled with it.
		scope_cancel(t.joining)
	case .Blocking:
		// A running call can't be interrupted. The task sees that it's cancelled when the call returns, and C that asks is told now.
		if t.blocking != nil do blocking_stop(t.blocking)
	}
}

// Whether a task of `s` on this thread is waiting for its turn.
@(private = "file")
scope_has_runnable :: proc "contextless" (s: ^Scope) -> bool {
	for t := s.first; t != nil; t = t.scope_next do if t.runnable do return true
	return false
}

// Until its tasks have finished, or, if it's `timed`, the owner's timer has gone off.
@(private = "file")
scope_wait :: proc "contextless" (s: ^Scope, timed := false) {
	t := current_task
	for s.active > 0 && (!timed || t.alarm != nil) {
		// The last task to finish wakes the owner, so anyone else waiting here would wait for good. And as wherever a task parks: one that's still queued from
		// an earlier wake would come straight back.
		core.invariant(s.owner == t && !t.runnable)
		t.joining = s
		t.wait = .Join
		schedule()
		t.joining = nil
	}
}

// Whether leaving the body of a scope now cancels its tasks: it's left early, or its owner is being stopped.
@(private = "file")
ends_early :: proc "contextless" (early: bool) -> bool {
	t := current_task
	return early || (t.cancelled || t.interrupted != 0) && t.shield == 0
}

// Runs what `onEnd` was given, last first, then waits for its tasks, first cancelling them if `early` or if one of those panicked. A task's panic comes out
// here. Safe to call twice.
@(export)
sl_scope_end :: proc "c" (s: ^Scope, early: bool) {
	if s.ended do return
	s.left = true
	early := early
	if s.on_end != nil && scope_run_on_end(s) do early = true
	if ends_early(early) do scope_cancel(s)
	scope_wait(s)
	// The count and the lists agree that nothing's left: a task still on one would finish into a scope that's been freed.
	core.invariant(s.active == 0 && s.first == nil && s.remotes == nil)
	s.ended = true
	t := current_task
	if s.interrupted_owner do t.interrupted -= 1
	core.invariant_slow(t.interrupted >= 0) // below nothing reads as interrupted for good, and every wait after this would give up at once
	if s.panic != nil {
		unwind_with(s.panic)
		s.panic = nil
	}
	cancel_due()
}

// `sl_scope_end` for the scope a fixture provides from, which has to end so its test can. If its tasks haven't ended `ns` after its body was left, says so,
// naming the fixture, and cancels them. Says which of these it was.
@(export)
sl_scope_end_within :: proc "c" (s: ^Scope, early: bool, ns: i64, fixture: cstring) -> abi.Scope_End {
	if s.ended do return .Ended
	s.left = true
	early := early
	if s.on_end != nil && scope_run_on_end(s) do early = true
	how := abi.Scope_End.Ended
	if !ends_early(early) && s.active > 0 {
		// Waits as `sl_scope_end` does, so the last task to finish wakes it at once, with the limit as a timer that wakes it too. Being cancelled or a task's
		// panic meanwhile cancels the tasks, as it would there, so they end.
		t := current_task
		timer_start(t, ns)
		scope_wait(s, timed = true)
		timer_stop(t)
		// A task whose own timer fell due with the limit is ready to run, and a tie goes to it. Each of those gets its turn, and a task that never stops giving
		// way still runs out of them.
		for turns := 0; s.active > 0 && turns < 1000 && scope_has_runnable(s) && sl_unwinding == .None; turns += 1 do sl_yield()
		if s.active > 0 {
			how = .Late
			early = true
			if can_write(libc.STDOUT_FILENO) do libc.fflush(libc.stdout)
			many, they: cstring = "s", "they were"
			if s.active == 1 do many, they = "", "it was"
			libc.fprintf(
				libc.stderr,
				"the fixture %s's scope was still waiting for %lld task%s %g s after its tests, so %s cancelled\n",
				fixture,
				s.active,
				many,
				f64(ns) / 1e9,
				they,
			)
		}
	}
	// What `sl_scope_end` does next, up to where a task's panic comes out, so this can say whether one did, whenever it was.
	if ends_early(early) do scope_cancel(s)
	scope_wait(s)
	if how == .Ended && s.panic != nil do how = .Task_Panicked
	sl_scope_end(s, early)
	return how
}
