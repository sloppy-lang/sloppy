package tasks

import "base:intrinsics"

import "../core"

// What a thread waits in when none of its tasks can run: descriptors that change, and other threads that have something for it. Each system's own part is in a
// file of its own. All of them say when a descriptor changes, not that it stays ready.

@(private)
reactor_init :: proc "contextless" () {
	if scheduler.reactor_ready do return
	scheduler.reactor_ready = true
	reactor_create()
}

// What wakes the reactor from outside the scheduler: the pool, or a signal, so it has to be usable from a handler.
@(private)
wake_listen :: proc "contextless" () {
	if scheduler.wake_ready do return
	scheduler.wake_ready = true
	reactor_init()
	reactor_listen()
}

// Another thread's reactor, after something's been pushed for it. A burst to a thread that's busy is one write: the first one sets `wake_pending`, and the rest
// see it until that thread looks.
@(private)
scheduler_wake :: proc "contextless" (to: ^Scheduler) {
	if !intrinsics.atomic_exchange(&to.wake_pending, true) do reactor_wake(to)
}

// A job that's come back, or a `Run` that's over, for the thread whose task is waiting for it. Once it's pushed that thread can run the task and the job, which
// is on its stack, is gone, so it isn't touched again.
@(private)
done_push :: proc "contextless" (home: ^Scheduler, job: ^Pool_Job) {
	head := intrinsics.atomic_load_explicit(&home.done, .Relaxed)
	for {
		job.next = head
		found, pushed := intrinsics.atomic_compare_exchange_weak(&home.done, head, job)
		if pushed do break
		head = found
	}
	scheduler_wake(home)
}

// After the reactor's woken. Saying it can be woken again comes first, so whatever's pushed after the lists are taken wakes it, and whatever came before is
// taken. These are all in one order with `scheduler_wake`'s, which is what that needs.
@(private)
collect_done :: proc "contextless" () {
	intrinsics.atomic_store(&scheduler.wake_pending, false)
	done := intrinsics.atomic_exchange(&scheduler.done, nil)
	newest := intrinsics.atomic_exchange(&scheduler.inbox, nil)
	given: ^Message // in the order they were sent
	for newest != nil {
		m := newest
		newest = m.next
		m.next = given
		given = m
	}
	for done != nil {
		job := done
		done = job.next
		scheduler.pool_pending -= 1
		// The job is on its task's stack, so the task has to have stayed where it was for as long as the job was out.
		core.invariant(job.task.wait == .Blocking)
		make_runnable(job.task)
		job.task = nil // so the task can tell this wake from any other
	}
	if given != nil do start_given(given)
}

@(private)
fd_ready :: proc "contextless" (f: ^Fd_State, readable, writable, gone: bool) {
	if gone {
		f.hung_up = true
		if f.gone != nil do cancel_fire(f.gone, .Cancelled)
	}
	if readable {
		f.read_ready = true
		if f.reader != nil do fd_wake(f.reader)
	}
	if writable {
		f.write_ready = true
		if f.writer != nil do fd_wake(f.writer)
	}
}
