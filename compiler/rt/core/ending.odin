package core

import "base:intrinsics"
import "core:sync"

import "../libc"

// What C gives `sl_at_end`, to release what it has kept of the program's values before what's still alive is counted. A program whose C never calls it links
// none of this.
@(private = "file")
Ending :: struct {
	call:   proc "c" (),
	before: ^Ending, // the one that was given before it, and so is called after it
}

@(private = "file")
last: ^Ending
@(private = "file")
endings_lock: sync.Atomic_Mutex

// Set by the first `sl_at_end`. Exported for the same reason as `sl_weak_freed`.
@(export)
sl_end_hook: proc "c" ()

@(export)
sl_at_end :: proc "c" (call: proc "c" ()) {
	ending := &space(Ending, 1)[0]
	ending.call = call
	{
		sync.atomic_mutex_guard(&endings_lock)
		ending.before = last
		last = ending
	}
	intrinsics.atomic_store_explicit(&sl_end_hook, call_each, .Release)
}

// For where the program has ended by itself, and has released what it's going to.
call_endings :: #force_inline proc "contextless" () {
	if hook := intrinsics.atomic_load_explicit(&sl_end_hook, .Acquire); hook != nil do hook()
}

// One at a time and without the lock, as what's called can give another.
@(private = "file")
call_each :: proc "c" () {
	for {
		sync.atomic_mutex_lock(&endings_lock)
		ending := last
		if ending != nil do last = ending.before
		sync.atomic_mutex_unlock(&endings_lock)
		if ending == nil do return
		call := ending.call
		libc.free(ending)
		call()
	}
}
