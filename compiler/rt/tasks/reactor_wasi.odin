package tasks

import "../libc"

// There's nothing to watch: WASI preview 1 has no sockets a program can make, and nothing runs beside it to wake it, so waiting is sleeping until the next
// timer. With none, it's sleeping for good, as a program does that waits for a stop: only once it sleeps does a page show the last of what it printed.

@(private = "file")
LONGEST :: i64(max(i32)) // milliseconds, as a browser's timer takes no more and would fire at once. Then the scheduler looks again

@(private)
reactor_create :: proc "contextless" () {
	scheduler.reactor_fd = -1
}

@(private)
reactor_add :: proc "contextless" (_: i32, _: u64) -> bool {
	return false
}

@(private)
reactor_again :: proc "contextless" (_: i32, _: u64) -> bool {
	return false
}

@(private)
reactor_once :: proc "contextless" (_: i32, _, _: bool, _: u64) -> bool {
	return false
}

@(private)
reactor_wait :: proc "contextless" (timeout_ms: i64) {
	if timeout_ms == 0 do return
	ms := timeout_ms < 0 ? LONGEST : min(timeout_ms, LONGEST)
	wait := libc.timespec{libc.time_t(ms / 1000), i32(ms % 1000) * 1_000_000}
	libc.nanosleep(&wait, nil)
}

@(private)
reactor_listen :: proc "contextless" () {}

@(private)
reactor_wake :: proc "contextless" (to: ^Scheduler) {}

@(private)
reactor_close :: proc "contextless" () {}
