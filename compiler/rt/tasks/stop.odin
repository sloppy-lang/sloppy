package tasks

import "base:intrinsics"

import "../core"

// Stopping the program: SIGTERM, SIGINT and `program.stop()`, and the tasks that wait for one of them.

// A signal handler sets the first of these on one thread, `program.stop()` the second on any, and all of them read both. They're kept apart so that forgetting
// the second after a test can't lose a signal. What's in this group is atomic.
@(private = "file")
stop: struct {
	asked:    i32, // the signal that asked first, or 0
	said:     bool,
	watched:  bool, // the signals have been looked at, and taken or left to whoever has them
	can_wake: bool, // `hears` is set, and its reactor can be woken
}
@(private = "file")
hears: ^Scheduler // the thread that hears about stopping, which isn't a worker
@(private)
stop_waiters: Channel // only for its list of who's waiting

@(private = "file")
stopping :: proc "contextless" () -> bool {
	return intrinsics.atomic_load(&stop.asked) != 0 || intrinsics.atomic_load(&stop.said)
}

// From a signal handler: it's all a handler can do, and the scheduler does the rest when it next looks.
@(private = "file")
wake_for_stop :: proc "contextless" () {
	if intrinsics.atomic_load(&stop.can_wake) do reactor_wake(hears)
}

// For a handler that takes SIGTERM or SIGINT, here or in a library.
@(export)
sl_program_note_stop :: proc "c" (sig: i32) {
	intrinsics.atomic_store(&stop.asked, sig)
	wake_for_stop()
}

// Whoever got there first keeps the signals, unless it's `import std/http`, which takes them with `sl_program_take_stop_signals`. Gooey has its own, and
// doesn't tell this, since it doesn't need the scheduler.
@(private = "file")
watch_for_stop :: proc "contextless" () {
	if !core.sl_worker_thread {
		wake_listen()
		hears = &scheduler
		intrinsics.atomic_store(&stop.can_wake, true)
	}
	if intrinsics.atomic_exchange(&stop.watched, true) do return
	stop_on_signals(whoever_has_them = false)
}

// A server's: SIGTERM and SIGINT stop it whatever they were set to, as a shell starting it in the background ignores SIGINT, and Ctrl-C to its group should
// still stop it. Not once a stop has been heard, when a second signal has to end the program.
@(export)
sl_program_take_stop_signals :: proc "c" () {
	if intrinsics.atomic_load(&stop.asked) != 0 do return
	intrinsics.atomic_store(&stop.watched, true)
	stop_on_signals(whoever_has_them = true)
}

// Wakes whoever waits for a stop, if there's been one.
@(private)
deliver_stop :: proc "contextless" () {
	if core.sl_worker_thread || !stopping() do return
	for stop_waiters.receivers != nil do wake_one(&stop_waiters, .Receiving)
}

// In a forked child, where those who waited aren't.
@(private)
stop_forget :: proc "contextless" () {
	intrinsics.atomic_store(&stop.can_wake, false)
	stop_waiters.receivers, stop_waiters.receivers_tail = nil, nil
}

// The signal that asked the program to stop, or 0.
@(export)
sl_program_stop_signal :: proc "c" () -> i64 {
	return i64(intrinsics.atomic_load(&stop.asked))
}

@(export)
sl_program_stopping :: proc "c" () -> bool {
	watch_for_stop()
	return stopping()
}

// Waits until the program's asked to stop, for `ns` at most, or with no limit if that's negative. Says whether it was.
@(export)
sl_program_wait_for_stop :: proc "c" (ns: i64) -> bool {
	watch_for_stop()
	if core.sl_worker_thread {
		// What's told about a stop is the first thread's list of waiters, so a task on another core has to look.
		LOOK_EVERY :: 20 * MILLISECOND
		until := ns < 0 ? max(u64) : sl_deadline_ns(ns)
		for !stopping() && !cancel_due() {
			now := sl_now_ns()
			if now >= until do break
			sl_sleep_ns(i64(min(until - now, LOOK_EVERY)))
		}
		return stopping()
	}
	t := current_task
	if ns > 0 && !stopping() && !cancel_due() do timer_start(t, ns)
	for !stopping() && !cancel_due() && (ns < 0 || t.alarm != nil) do channel_wait(&stop_waiters, .Receiving)
	timer_stop(t)
	return stopping()
}

@(export)
sl_program_stop :: proc "c" () {
	intrinsics.atomic_store(&stop.said, true)
	deliver_stop()
	if core.sl_worker_thread do wake_for_stop()
}

// For after a test: forgets that `program.stop()` was called.
@(export)
sl_program_stop_release :: proc "c" () {
	intrinsics.atomic_store(&stop.said, false)
}
