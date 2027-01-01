package tasks

import "../core"
import "../libc"

// What wakes a task at a time of its own: sleeps, limits on other waits, and the deadlines of a `Cancel`. They're in a heap. Deadlines on descriptors are on a
// list that's swept now and then, as nearly all of them are over long before they're due.

@(private = "file")
SWEEP_EVERY :: 100 * MILLISECOND
// The least between two sweeps that a deadline about to pass brings forward, so many waits ending close together are swept together.
@(private = "file")
SWEEP_APART :: 5 * MILLISECOND

// One per timed wait, made and let go of on the thread whose heap it's in, so they're kept on a list of that thread's, as many as were ever waiting at once, as
// the runtime's other free lists keep their peak.
@(private)
alarm_new :: proc "contextless" () -> ^Alarm {
	alarm := scheduler.free_alarms
	if alarm != nil {
		scheduler.free_alarms = alarm.next_free
	} else {
		alarm = (^Alarm)(libc.malloc(size_of(Alarm)))
		if alarm == nil do libc.abort()
	}
	alarm^ = {}
	return alarm
}

@(private = "file")
alarm_free :: proc "contextless" (alarm: ^Alarm) {
	when core.ADDRESS_SANITIZER {
		libc.free(alarm)
	} else {
		alarm.next_free = scheduler.free_alarms
		scheduler.free_alarms = alarm
	}
}

@(private)
timer_push :: proc "contextless" (t: Timer) {
	if scheduler.timer_count == len(scheduler.timers) do grow(&scheduler.timers, max(64, 2 * len(scheduler.timers)))
	timers, at := scheduler.timers, scheduler.timer_count
	scheduler.timer_count += 1
	for at > 0 {
		parent := (at - 1) / 2
		if timers[parent].deadline <= t.deadline do break
		timers[at] = timers[parent]
		at = parent
	}
	timers[at] = t
}

// Puts `t` in at `hole`, or further down if something there is due before it.
@(private = "file")
timer_sift_down :: proc "contextless" (hole: int, t: Timer) {
	timers, at := scheduler.timers[:scheduler.timer_count], hole
	for {
		child := 2 * at + 1
		if child >= len(timers) do break
		if child + 1 < len(timers) && timers[child + 1].deadline < timers[child].deadline do child += 1
		if timers[child].deadline >= t.deadline do break
		timers[at] = timers[child]
		at = child
	}
	timers[at] = t
}

@(private = "file")
timer_pop :: proc "contextless" () -> Timer {
	scheduler.timer_count -= 1
	top, last := scheduler.timers[0], scheduler.timers[scheduler.timer_count]
	if scheduler.timer_count > 0 do timer_sift_down(0, last)
	// Or the heap had one out of order, and something later has already been taken for the first.
	core.invariant(scheduler.timer_count == 0 || scheduler.timers[0].deadline >= top.deadline)
	return top
}

// A cancelled sleep's timer can have a long way to go, so once they're most of the heap, they're cleared out.
@(private)
timer_cancelled :: proc "contextless" () {
	scheduler.cancelled_timers += 1
	if scheduler.cancelled_timers <= 64 || scheduler.cancelled_timers <= scheduler.timer_count / 2 do return
	kept := 0
	for t in scheduler.timers[:scheduler.timer_count] {
		if wanted(t) {
			scheduler.timers[kept] = t
			kept += 1
		} else {
			alarm_free(t.alarm)
		}
	}
	scheduler.timer_count = kept
	scheduler.cancelled_timers = 0
	#reverse for t, at in scheduler.timers[:kept / 2] do timer_sift_down(at, t)
}

@(private = "file")
wanted :: proc "contextless" (t: Timer) -> bool {
	return t.alarm.task != nil || t.alarm.run != nil
}

// For tests.
@(export)
sl_timers_pending :: proc "c" () -> i64 {
	return i64(scheduler.timer_count)
}

// A sleep, or a limit on how long a wait on a channel can last.
@(private)
timer_start :: proc "contextless" (t: ^Task, ns: i64) {
	alarm := alarm_new()
	core.invariant(t.alarm == nil && !t.finished) // a task has one timer: a second would leave the first able to wake it out of whatever it waits for next
	alarm.task = t
	t.alarm = alarm
	scheduler.sleepers += 1
	timer_push({sl_deadline_ns(ns), alarm})
}

// It stays in the heap until it's due or cleared out, with nobody to wake.
@(private)
timer_stop :: proc "contextless" (t: ^Task) {
	if t.alarm == nil do return
	t.alarm.task = nil
	t.alarm = nil
	scheduler.sleepers -= 1
	timer_cancelled()
}

@(private)
fire_timers :: proc "contextless" (now: u64) {
	// Every timer in the heap is someone's or is waiting to be cleared out, and each is counted in one place.
	core.invariant(scheduler.timer_count == scheduler.sleepers + scheduler.cancelled_timers)
	// Timers from cancelled sleeps are dropped here too.
	for scheduler.timer_count > 0 && (scheduler.timers[0].deadline <= now || !wanted(scheduler.timers[0])) {
		alarm := timer_pop().alarm
		if run := alarm.run; run != nil {
			cancel := run.cancel
			run.alarm = nil
			scheduler.sleepers -= 1
			cancel_fire(cancel, .Timed_Out)
		} else if t := alarm.task; t != nil {
			core.invariant(t.alarm == alarm) // what `timer_start` set on both sides
			t.alarm = nil
			scheduler.sleepers -= 1
			// If it was a limit on a wait, it comes off that, unless another thread has just taken it off and is telling it so.
			if channel_unpark(t) do make_runnable(t)
		} else {
			scheduler.cancelled_timers -= 1
		}
		alarm_free(alarm)
	}
}

@(private)
deadline_add :: proc "contextless" (t: ^Task) {
	t.deadline_prev = nil
	t.deadline_next = scheduler.deadlines
	if scheduler.deadlines != nil do scheduler.deadlines.deadline_prev = t
	scheduler.deadlines = t
	// One that ends before the next sweep brings it forward, so a wait of a millisecond isn't one of a hundred.
	if t.fd_deadline < scheduler.next_sweep do scheduler.next_sweep = t.fd_deadline
}

@(private)
deadline_remove :: proc "contextless" (t: ^Task) {
	core.invariant(t.deadline_prev != nil || scheduler.deadlines == t) // it's on the list: taking one off twice would cut the list at wherever it used to be
	if t.deadline_prev != nil do t.deadline_prev.deadline_next = t.deadline_next
	else do scheduler.deadlines = t.deadline_next
	if t.deadline_next != nil do t.deadline_next.deadline_prev = t.deadline_prev
}

@(private)
sweep_deadlines :: proc "contextless" (now: u64) {
	soonest: u64
	for t := scheduler.deadlines; t != nil; {
		next := t.deadline_next
		if t.fd_deadline <= now {
			t.timed_out = true
			fd_wake(t)
		} else if soonest == 0 || t.fd_deadline < soonest {
			soonest = t.fd_deadline
		}
		t = next
	}
	// The next is when the soonest of what's left ends, if that's before a sweep would come round anyway.
	scheduler.next_sweep = now + SWEEP_EVERY
	if soonest != 0 && soonest < scheduler.next_sweep do scheduler.next_sweep = max(soonest, now + SWEEP_APART)
}
