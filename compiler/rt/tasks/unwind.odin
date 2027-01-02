package tasks

import "../abi"
import "../core"
import "../libc"

// A task on its way out, because it panicked or was cancelled.
//
// Nothing here jumps anywhere. Generated code looks at `sl_unwinding` after anything that can fail or wait, and leaves what it's in.

@(require, thread_local = "initialexec", link_name = "sl_unwinding")
sl_unwinding: abi.Unwinding

// The same question as a call, for a debug build's code.
@(export)
sl_unwound :: proc "c" () -> bool {
	return sl_unwinding != .None
}

// If this task has been cancelled, starts it unwinding. Every blocking operation checks this before and after parking.
@(private)
cancel_due :: proc "contextless" () -> bool {
	t := current_task
	if !t.cancelled && t.interrupted == 0 || t.shield > 0 do return false
	if sl_unwinding == .None {
		if core.sl_draining do return cancel_in_drop()
		sl_unwinding = .Cancel
	}
	return true
}

// A `drop` waits with a cancel due, which it can't unwind for, so it goes on waiting. In what's given to `update` it can't do that either.
@(private = "file", cold)
cancel_in_drop :: #force_no_inline proc "contextless" () -> bool {
	if current_task.held > 0 do core.sl_panic(current_task.held_where, current_task.held_why)
	return false
}

// If nothing's reading stderr, the message is dropped rather than every task waiting for it. Up to PIPE_BUF, a write to a pipe that says it's writable doesn't
// block, and doesn't mix with anyone else's.
@(private, cold)
report_panic :: proc "contextless" (place: cstring, why: string) {
	PIPE_BUF :: 512 when ODIN_OS == .Darwin else 4096
	if can_write(libc.STDOUT_FILENO) do libc.fflush(libc.stdout)
	text: [PIPE_BUF]u8 = ---
	n := int(libc.snprintf(raw_data(text[:]), len(text), "%s: panic: %.*s\n", core.place_said(place), i32(len(why)), raw_data(why)))
	if core.sl_starting != nil && n > 0 && n < len(text) {
		n += int(libc.snprintf(raw_data(text[n:]), uint(len(text) - n), "while starting `%s`, before `main`\n", core.sl_starting))
	}
	if n >= len(text) {
		n = len(text) - 1
		text[n - 1] = '\n'
	}
	if n > 0 && can_write(libc.STDERR_FILENO) do libc.write(libc.STDERR_FILENO, raw_data(text[:]), uint(n))
	core.sl_print_trace()
}

// Starts this task unwinding with `panic`, which has been said already, and which this takes. If it's unwinding with one, that stays the one. In a `drop` it
// can't unwind, so the program ends, as with a panic that nothing catches.
@(private)
unwind_with :: proc "contextless" (panic: ^abi.String) {
	if core.sl_draining {
		core.release(panic)
		libc.fflush(libc.stdout)
		libc.exit(101)
	}
	t := current_task
	if t.panic != nil do core.release(panic)
	else do t.panic = panic
	sl_unwinding = .Panic
}

@(private)
copied :: proc "contextless" (text: string) -> ^abi.String {
	return core.sl_string_copy(raw_data(text), i64(len(text)))
}

// A panic starts unwinding the current task instead of ending the program, so these return. Generated code checks right after.
@(export, cold)
sl_panic_soft :: proc "c" (place, why: cstring) {
	what := string(why)
	report_panic(place, what)
	unwind_with(copied(what))
}

// C returned nothing where its declaration says it returns something. If the task is stopping already, that's how C comes back once it's been told to.
@(export, cold)
sl_panic_null :: proc "c" (place, why: cstring) {
	if sl_unwinding == .None do sl_panic_soft(place, why)
}

// It takes `why`.
@(export, cold)
sl_panic_string_soft :: proc "c" (place: cstring, why: ^abi.String) {
	report_panic(place, core.text_of(why))
	unwind_with(why)
}

// The same as `sl_panic_soft`, without saying so: a failed `assert` or a `snapshot` that differs in a test program has said what failed already.
@(export, cold)
sl_panic_quiet :: proc "c" (_, why: cstring) {
	core.sl_print_trace()
	unwind_with(copied(string(why)))
}

// The message of the panic being unwound, and stops the unwinding.
@(export)
sl_take_panic :: proc "c" () -> ^abi.String {
	core.invariant(!core.sl_draining) // a panic in a `drop` has ended the program, so this one is from before it, and what it unwinds isn't done unwinding
	t := current_task
	message := t.panic
	t.panic = nil
	sl_unwinding = .None
	return message
}

// Cleanup runs with unwinding paused and cancellation held off, since it mustn't be cut short itself. A panic being unwound is put aside with the flag, so that
// a `catchPanic` in the cleanup can only catch what the cleanup itself did. Inside `sl_hold_still` it doesn't put off a cancel, as nothing there may wait.
@(export)
sl_defer_begin :: proc "c" () -> abi.Defer {
	t := current_task
	saved := abi.Defer{sl_unwinding, t.panic}
	sl_unwinding = .None
	t.panic = nil
	if t.held == 0 do t.shield += 1
	return saved
}

// Called, not copied, where the runtime uses it, as the generated code does: it's never somewhere a call costs anything, and each copy cost about 40 bytes.
@(export)
sl_defer_end :: #force_no_inline proc "c" (saved: abi.Defer) {
	t := current_task
	if t.held == 0 do t.shield -= 1
	// The first panic wins. A new one in the cleanup still takes over from a cancel, and so does a cancel inside `sl_hold_still`, where it means the cleanup
	// waited, for `sl_hold_still` to say so.
	if saved.panic != nil {
		core.release(t.panic)
		t.panic = saved.panic
	}
	if sl_unwinding != .Panic && (t.held == 0 || saved.unwinding != .None) do sl_unwinding = saved.unwinding
}

// Whether a panic among the tasks of a scope this task owns is due to come out at that scope's end.
@(export)
sl_task_interrupted :: proc "c" () -> bool {
	return current_task.interrupted > 0
}

// Whether it's inside `sl_hold_still`, where giving way is a panic.
@(export)
sl_task_held :: proc "c" () -> bool {
	return current_task.held > 0
}

// Runs `f`, which is lent. Anything in it that would give way stops there as a panic, instead of letting another task in.
//
// Being interrupted is what every blocking operation already looks at, before and after parking, so it stops at the first of them and unwinds back to here, and
// what's in a `defer` around this doesn't get to wait either. Nor does one in `f`, whose cancel `sl_defer_end` lets go on to here.
@(export)
sl_hold_still :: proc "c" (f: ^abi.Closure) {
	WHY :: "what's given to `update` can't give way: it slept, or used a channel or something else that waits, " +
		"and another task would have changed this `Atom` and had that lost"
	t := current_task
	shield, outer, called_at := t.shield, t.held_where, core.sl_where
	t.shield = 0
	t.interrupted += 1
	t.held += 1
	t.held_where = called_at
	t.held_why = WHY
	closure_run(f)
	t.held_where = outer
	t.held -= 1
	t.interrupted -= 1
	t.shield = shield
	// Unwinding as a cancel here means `f` gave way, which is a panic. A task that really is being cancelled goes on unwinding as a cancel, and so does one
	// that something outside this still interrupts, which says what happened when the unwinding reaches it.
	if sl_unwinding == .Cancel && t.interrupted == 0 && !t.cancelled do sl_panic_soft(called_at, WHY)
}

// A panic said to be at the line that called the innermost `sl_hold_still` this task is in. It takes `why`.
@(export)
sl_panic_held :: proc "c" (why: ^abi.String) {
	sl_panic_string_soft(current_task.held_where, why)
}
