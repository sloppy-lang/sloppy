package tasks

import "core:sync"

import "../abi"
import "../core"

// `Cancel`: a deadline, or a word from any task, that stops the work running under it.

// A `Cancel` that's gone to another core can have runs on any of them, so its state is under one of a set of locks, as a channel's is. One that's stayed on its
// thread never takes it. With one lock for them all, twelve cores each running work under a `Cancel` of their own took 18 times as long.
@(private = "file")
locks: [64]Apart_Lock

@(private = "file")
lock_take :: proc "contextless" (c: ^Cancel) -> (shared: bool) {
	shared = .Shared in c.flags
	if shared do sync.lock(lock_of(c, &locks))
	return
}

@(private = "file")
lock_give :: proc "contextless" (c: ^Cancel, taken: bool) {
	if taken do sync.unlock(lock_of(c, &locks))
}

// Below 0, `ns` is no deadline.
@(export)
sl_cancel_new :: proc "c" (ns: i64) -> ^Cancel {
	c := (^Cancel)(core.sl_alloc(size_of(Cancel), nil))
	if ns >= 0 do c.deadline = sl_deadline_ns(ns)
	return c
}

// How long `c` has left on `sl_now_ns`'s clock, or -1 with no deadline, for a library that tells a server when to give up. Checked here rather than at cancel
// time, so a caller that asks just as the deadline passes gets 0 rather than a deadline that's already gone but unreported.
@(export)
sl_cancel_due :: proc "c" (c: ^Cancel) -> i64 {
	if c.deadline == 0 do return -1
	now := sl_now_ns()
	return c.deadline > now ? i64(c.deadline - now) : 0
}

@(private = "file")
run_interrupt :: proc "contextless" (r: ^Cancel_Run) {
	r.fired = true
	r.task.interrupted += 1
	interrupt_task(r.task)
}

// Each run is interrupted as leaving a scope interrupts a task. Every blocking operation already checks for that, so the work stops at the first one and
// unwinds back to its run, and no further. A run on another thread is that thread's to interrupt, so the thread is told, and looks for the runs it has.
@(private)
cancel_fire :: proc "contextless" (c: ^Cancel, why: abi.Cancel_State) {
	others: [WORKERS_MOST + 2]^Scheduler = ---
	count := 0
	{
		shared := lock_take(c)
		defer lock_give(c, shared)
		if c.state != .Live do return
		c.state = why
		for r := c.runs; r != nil; r = r.next {
			if r.fired do continue
			if r.home == &scheduler {
				run_interrupt(r)
				continue
			}
			told := false
			for other in others[:count] do told ||= other == r.home
			if told do continue
			others[count] = r.home
			count += 1
		}
	}
	// Not under the lock, as it's the first thing each of them wants. Told under it, stopping work on eight cores took 1.7 times as long.
	for other in others[:count] {
		core.retain(c)
		post(other, Fire_Cancel{c})
	}
}

// On the thread that was told, with a hold on `c` that came with the message. It may have started another run since, which hears about it just as if it had
// been there all along.
@(private)
cancel_deliver :: proc "contextless" (c: ^Cancel) {
	if sync.guard(lock_of(c, &locks)) {
		for r := c.runs; r != nil; r = r.next do if r.home == &scheduler && !r.fired do run_interrupt(r)
	}
	core.release(c)
}

@(export)
sl_cancel_cancel :: proc "c" (c: ^Cancel) {
	cancel_fire(c, .Cancelled)
}

// Fires it if it's past its deadline, which does nothing if it's already over.
@(private = "file")
fire_if_past :: proc "contextless" (c: ^Cancel) {
	if c.deadline != 0 && sl_now_ns() >= c.deadline do cancel_fire(c, .Timed_Out)
}

@(export)
sl_cancel_state :: proc "c" (c: ^Cancel) -> abi.Cancel_State {
	fire_if_past(c)
	shared := lock_take(c)
	defer lock_give(c, shared)
	return c.state
}

// Runs `f`, which is lent, until it returns or `c` is cancelled or runs out. `Live` if it returned, and otherwise why it was stopped.
@(export)
sl_cancel_run :: proc "c" (c: ^Cancel, f: ^abi.Closure) -> abi.Cancel_State {
	t := current_task
	run := Cancel_Run{cancel = c, task = t, home = &scheduler}
	fire_if_past(c)
	shared := lock_take(c)
	before := c.state
	if before != .Live {
		lock_give(c, shared)
		return before
	}
	run.next = c.runs
	if c.runs != nil do c.runs.prev = &run
	c.runs = &run
	lock_give(c, shared)
	if c.deadline != 0 {
		// Each run has its own, on its own thread, so that whichever goes last doesn't have to reach into another's timers.
		alarm := alarm_new()
		alarm.run = &run
		run.alarm = alarm
		scheduler.sleepers += 1
		timer_push({c.deadline, alarm})
	}
	closure_run(f)
	if alarm := run.alarm; alarm != nil {
		alarm.run = nil
		scheduler.sleepers -= 1
		timer_cancelled()
	}
	shared = lock_take(c)
	if run.prev != nil do run.prev.next = run.next
	else do c.runs = run.next
	if run.next != nil do run.next.prev = run.prev
	lock_give(c, shared)
	if !run.fired do return .Live
	t.interrupted -= 1
	// Only what this run started stops here: a real cancel, a panic, or an outer run that fired too, all carry on.
	if sl_unwinding != .Cancel || t.interrupted != 0 || t.cancelled do return .Live
	sl_unwinding = .None
	return c.state
}
