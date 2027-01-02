package core

import "../abi"
import "../libc"

// What C calls to wait, as it does in a program without tasks. Nothing else can run meanwhile there, so the thread waits. A program with tasks is linked with
// `--wrap` for each of these, which makes C's calls those of rt/tasks/waiting.odin instead. So only one whose C calls them has the scheduler's part of it.

@(export)
sl_wait_turn :: proc "c" () -> bool {
	return true
}

@(export)
sl_wait_ns :: proc "c" (ns: i64) -> bool {
	wait_ns_here(ns)
	return true
}

@(export)
sl_wait_fd :: proc "c" (fd: i32, what: abi.Fd_Fors, ns: i64) -> abi.Fd_Wait {
	check_what_for(what)
	return wait_fd_here(fd, what, ns)
}

@(export)
sl_wait_call :: proc "c" (call: proc "c" (rawptr), arg: rawptr) -> bool {
	call(arg)
	return true
}

// Refuses what C may not ask for, which would be one thing here and another in a program with tasks.
check_what_for :: proc "contextless" (what: abi.Fd_Fors) {
	if what & {.Read, .Write} != {} && what - {.Read, .Write, .Anyway} == {} do return
	why: [128]u8 = ---
	libc.snprintf(raw_data(why[:]), len(why), "`what` is %d: pass SL_TO_READ, SL_TO_WRITE or both, with or without SL_ANYWAY", transmute(i32)what)
	sl_panic("sl_wait_fd", cstring(raw_data(why[:])))
}

wait_ns_here :: proc "contextless" (ns: i64) {
	if ns <= 0 do return
	left: libc.timespec
	left.tv_sec = libc.time_t(ns / 1_000_000_000)
	left.tv_nsec = type_of(left.tv_nsec)(ns % 1_000_000_000)
	for libc.nanosleep(&left, &left) != .OK && libc.errno() == .EINTR {}
}

// A descriptor that can't be waited for is ready, as what C does with it next says what's wrong with it. That's so of -1 too, which `poll` would wait on.
wait_fd_here :: proc "contextless" (fd: i32, what: abi.Fd_Fors, ns: i64) -> abi.Fd_Wait {
	if fd < 0 do return .Ready
	one := libc.pollfd{fd = libc.FD(fd)}
	if .Read in what do one.events += {.IN}
	if .Write in what do one.events += {.OUT}
	began, left := ns > 0 ? now_ns() : 0, ns
	for {
		// It takes whole milliseconds, and at most so many of them.
		n := libc.poll(&one, 1, left < 0 ? -1 : i32(min(left / 1_000_000 + i64(left % 1_000_000 != 0), i64(max(i32)))))
		if n > 0 || n < 0 && libc.errno() != .EINTR do return .Ready
		if ns > 0 do left = max(ns - (now_ns() - began), 0)
		if n == 0 && left == 0 do return .Timeout
	}
}
