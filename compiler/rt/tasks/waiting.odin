package tasks

import "../abi"
import "../core"
import "../libc"
import "base:intrinsics"

// What C calls to wait in a program with tasks, where only the task that called it waits. It's linked so that C's calls of `sl_wait_ns` and the others come
// here: see rt/core/waiting.odin, which has what they do in a program without.

// Whether this is where no task can give way: on a thread of the pool's or of C's own, and in a `blocking` call that's made where its task is.
@(private = "file")
off_the_tasks :: #force_inline proc "contextless" () -> bool {
	return current_task == nil || blocking_now != nil
}

// And in what's given to `update` too, where another task would change what it's changing. C holds the thread there, as a `blocking fn` does.
@(private = "file")
holds_the_thread :: #force_inline proc "contextless" () -> bool {
	return off_the_tasks() || current_task.held > 0
}

// Whether the task is on its way out: it's been cancelled, or something that C called back or asked for was a panic.
@(private = "file")
stopping :: proc "contextless" () -> bool {
	return sl_unwinding != .None || cancel_due()
}

// What C does in the function that `drops` names is what's left to clean up. So a wait there isn't cut short, as it isn't in a `defer`.
@(private = "file")
begin_wait :: proc "contextless" () -> (cleanup: bool, saved: abi.Defer, goes_on: bool) {
	if core.sl_draining do return true, sl_defer_begin(), true
	return false, {}, !stopping()
}

@(private = "file")
end_wait :: proc "contextless" (cleanup: bool, saved: abi.Defer) -> (goes_on: bool) {
	if !cleanup do return !stopping()
	sl_defer_end(saved)
	return true
}

@(export, link_name = "__wrap_sl_wait_turn")
wait_turn :: proc "c" () -> bool {
	if holds_the_thread() do return true
	cleanup, saved, goes_on := begin_wait()
	if goes_on do sl_yield()
	return end_wait(cleanup, saved)
}

@(export, link_name = "__wrap_sl_wait_ns")
wait_ns :: proc "c" (ns: i64) -> bool {
	if holds_the_thread() {
		hold_ns(ns)
		return true
	}
	cleanup, saved, goes_on := begin_wait()
	if goes_on do sl_sleep_ns(ns)
	return end_wait(cleanup, saved)
}

@(export, link_name = "__wrap_sl_wait_call")
wait_call :: proc "c" (call: proc "c" (rawptr), arg: rawptr) -> bool {
	if holds_the_thread() {
		call(arg)
		return true
	}
	cleanup, saved, _ := begin_wait()
	sl_blocking_extern(call, arg) // in a task that's stopping too, as C has it made for what it does
	return end_wait(cleanup, saved)
}

// What it waits for can be another task's to do, so in what's given to `update` it's a panic, as anything else there that gives way is. C is told that it was
// stopped, and the panic goes on once it's back. What has to be finished all the same holds the thread.
@(export, link_name = "__wrap_sl_wait_fd")
wait_fd :: proc "c" (fd: i32, what: abi.Fd_Fors, ns: i64) -> abi.Fd_Wait {
	core.check_what_for(what)
	cleanup := .Anyway in what || core.sl_draining
	if off_the_tasks() || cleanup && current_task.held > 0 do return hold_fd(fd, what, ns)
	if cleanup {
		saved := sl_defer_begin()
		defer sl_defer_end(saved)
		return wait_for_sides(fd, what, ns)
	}
	if stopping() do return .Cancelled
	return wait_for_sides(fd, what, ns)
}

// C may close the descriptor after any wait and say nothing, and another can have its number by the next. So every wait asks the kernel anew, and nothing's
// kept once nobody waits. The kernel says at once how it is by then, so what C left of what it was told of before isn't missed.
@(private = "file")
wait_for_sides :: proc "contextless" (fd: i32, what: abi.Fd_Fors, ns: i64) -> abi.Fd_Wait {
	if fd < 0 || ns == 0 do return hold_fd(fd, what, ns)
	when core.SIM do if sim.on do sim_waits_on(fd)
	reading, writing := .Read in what, .Write in what
	f := fd_known(fd)
	if f != nil && (reading && f.reader != nil || writing && f.writer != nil) do return taken(fd, what, reading && f.reader != nil)
	// While others can run, the reactor is asked once a millisecond at most, and C that reads a long answer piece by piece would wait as long for each.
	if looks_first() && core.wait_fd_here(fd, what, 0) == .Ready do return go_on()
	reactor_init()
	deadline := ns < 0 ? 0 : sl_deadline_ns(ns)
	if f != nil && f.registered && !f.once {
		f.read_ready, f.write_ready, f.hung_up = false, false, false
		if !reactor_again(fd, f.epoch) do sl_fd_forget(fd) // it was closed since, and this is another
	}
	// What the reactor won't take, as a file, is asked about as it would be without tasks.
	if f == nil || !f.registered {
		epoch := next_epoch()
		if !reactor_once(fd, reading, writing, epoch) {
			waited := hold_fd(fd, what, ns)
			return waited == .Ready ? go_on() : waited
		}
		f = fd_state(fd)
		f^ = {registered = true, once = true, epoch = epoch}
	} else if f.once && !reactor_once(fd, reading || f.reader != nil, writing || f.writer != nil, f.epoch) {
		return hold_fd(fd, what, ns)
	}
	if reading do f.reader = current_task
	if writing do f.writer = current_task
	waited := fd_park(fd, deadline)
	f = fd_state(fd) // the table may have moved
	if !f.once do return waited
	// The reactor may have said its one thing by now, or only hears of this side, and another task can still be waiting for the other. If the reactor won't take
	// it again, that one is woken to find out why.
	if f.reader == nil && f.writer == nil do f^ = {}
	else if !reactor_once(fd, f.reader != nil, f.writer != nil, f.epoch) do fd_ready(f, readable = true, writable = true, gone = false)
	return waited
}

// A simulated test asks the reactor each time, so there it's for the seed to say who goes on.
@(private = "file")
looks_first :: #force_inline proc "contextless" () -> bool {
	when core.SIM do if sim.on do return false
	return scheduler.run_head != nil
}

// What a task waits for is there already, so it goes on. Once it has for a millisecond, the others get a turn.
@(private)
go_on :: proc "contextless" () -> abi.Fd_Wait {
	@(thread_local = "localexec")
	last: struct { // the turn in which this was last called, and when it first was in that turn
		turn:  u32,
		since: u64,
	}
	now, turn := sl_now_ns(), intrinsics.atomic_load_explicit(&scheduler.turns, .Relaxed)
	if last.turn != turn {
		last = {turn, now}
	} else if now - last.since >= MILLISECOND {
		sl_yield()
		if stopping() do return .Cancelled
	}
	return .Ready
}

// A second task waits for the same side, which would take the first's place. It's the program's or C's mistake, and a panic in the second. If C says that it
// goes on whatever happens, it may never come back, so then it ends the program.
@(private = "file", cold)
taken :: proc "contextless" (fd: i32, what: abi.Fd_Fors, reading: bool) -> abi.Fd_Wait {
	why: [200]u8 = ---
	libc.snprintf(raw_data(why[:]), len(why), "two tasks are waiting to %s descriptor %d: use what C has open there, such as a connection, in one task at a time",
		cstring(reading ? "read from" : "write to"), fd)
	if .Anyway in what do core.sl_panic("sl_wait_fd", cstring(raw_data(why[:])))
	sl_panic_soft("sl_wait_fd", cstring(raw_data(why[:])))
	return .Cancelled
}

// One byte of stdin. A task that's stopping gets none, and what's been read already is left for the next to ask.
@(export, link_name = "__wrap_sl_stdin_byte")
stdin_byte :: proc "c" (wait_ns: i64) -> i64 {
	if off_the_tasks() do return core.stdin_byte_here(wait_ns)
	return stopping() ? -1 : core.stdin_byte_by(wait_ns, stdin_wait, sl_stdin_read)
}

// Where the thread waits. In a simulated test nothing else can run meanwhile either, so the clock moves on by as long.
@(private = "file")
hold_ns :: proc "contextless" (ns: i64) {
	when core.SIM do if sim.on {
		sim_hold(ns)
		return
	}
	core.wait_ns_here(ns)
}

@(private = "file")
hold_fd :: proc "contextless" (fd: i32, what: abi.Fd_Fors, ns: i64) -> abi.Fd_Wait {
	when core.SIM do if sim.on && fd >= 0 {
		sim_waits_on(fd)
		waited := core.wait_fd_here(fd, what, 0)
		if waited == .Ready || ns == 0 do return waited
		if ns < 0 do sim_stuck()
		sim_hold(ns)
		return .Timeout
	}
	return core.wait_fd_here(fd, what, ns)
}
