package tasks

import "base:intrinsics"

// C functions marked `blocking`.

@(private = "file", thread_local = "localexec")
blocking_now: ^Blocking_Call // the one this thread is in

// For C that a `blocking fn` calls: whether the task that's waiting for it has been cancelled, so it may as well stop. Elsewhere it's false.
@(export)
sl_cancelled :: proc "c" () -> bool {
	now := blocking_now
	if now == nil || !intrinsics.atomic_load_explicit(&now.stop, .Relaxed) do return false
	now.said = true
	return true
}

// Has `sl_cancelled` say so from now on.
@(private)
blocking_stop :: proc "contextless" (call: ^Blocking_Call) {
	intrinsics.atomic_store_explicit(&call.stop, true, .Relaxed)
}

@(private = "file")
blocking_call :: proc "c" (arg: rawptr) {
	call := (^Blocking_Call)(arg)
	outer := blocking_now
	blocking_now = call
	call.run(call.arg)
	blocking_now = outer
}

// It's made here when it would hold up no one, and inside an `Atom`'s `update`, where giving way is a panic and C holds everything up as it always has.
// Otherwise it's made on the pool. Being cancelled meanwhile doesn't unwind the task, as what came back may be something the program has to close. It's left
// for the task's next wait to notice.
//
// C that asks is told from the start if its task was cancelled already, and on the pool as soon as it is. A call made here is told what was so when it started,
// as nothing else on this thread runs meanwhile. One inside `update` or a `defer` can't stop, so it's told false. When C was told true, the task stops as soon
// as it's back, and the generated code releases what came back.
@(export)
sl_blocking_extern :: proc "c" (run: proc "c" (rawptr), arg: rawptr) {
	t := current_task
	call := Blocking_Call{run = run, arg = arg, stop = (t.cancelled || t.interrupted > 0) && t.shield == 0 && t.held == 0}
	if without_pool() || alone() || t.held > 0 {
		blocking_call(&call)
	} else {
		t.blocking = &call
		pool_park(blocking_call, &call)
		t.blocking = nil
	}
	if call.said do cancel_due()
}
