package core

import "base:intrinsics"

import "../libc"

// The clock that only goes forward, in ns since some time in the past.
@(private)
now_ns :: proc "contextless" () -> i64 {
	return read_clock(.MONOTONIC)
}

// The time of day, in ns since 1970.
@(private)
unix_ns :: proc "contextless" () -> i64 {
	return read_clock(.REALTIME)
}

@(private = "file")
read_clock :: proc "contextless" (clock: libc.Clock) -> i64 {
	now: libc.timespec
	libc.clock_gettime(clock, &now)
	return i64(now.tv_sec) * 1_000_000_000 + i64(now.tv_nsec)
}

// What `time.TestClock` holds the time of day at, or NOT_HELD. Tasks can read it from more than one thread, and one word means a reader never sees half of a change.
@(private = "file")
held: i64 = NOT_HELD
@(private)
NOT_HELD :: min(i64)

@(export)
sl_clock_hold :: proc "c" (nanos: i64) {
	intrinsics.atomic_store_explicit(&held, nanos, .Relaxed)
}

@(export)
sl_clock_held :: proc "c" () -> i64 {
	return intrinsics.atomic_load_explicit(&held, .Relaxed)
}

@(export)
sl_clock_release :: proc "c" () {
	sl_clock_hold(NOT_HELD)
}
