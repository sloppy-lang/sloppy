#+build linux, darwin
package tasks

import "base:intrinsics"
import "core:sync"

import "../core"
import "../libc"

// The watchdog: a thread that notices when a scheduler hasn't come back to choose what runs next for longer than SLOPPY_WATCHDOG_MS (1000 by default, or `off`)
// while something else on that thread is waiting to run. It says so on stderr once, and again when the scheduler is back. Otherwise a task that never parks is
// silent: it holds up every other task on its thread, including a server's other requests and a job's heartbeats, and nothing says why.
//
// A scheduler pays for it with a count it adds to each time it chooses (a plain store), a pointer it stores at each switch, and saying when it waits in the
// reactor. Time is only measured here, by how long this thread slept. If it slept a lot longer than it asked, the whole process was stopped, as by a debugger,
// or this thread wasn't run, and that time counts for no one. While every scheduler is waiting it sleeps until one stops, so an idle program stays idle.
// Gooey's frame loop counts as waiting outside `frame_tasks`, since it waits for input and draws on its own schedule. A `blocking` C call parks its task or is
// made when nothing else could be waiting.

@(private)
watch_waiting :: proc "contextless" (waiting: bool) {
	if waiting {
		intrinsics.atomic_store_explicit(&scheduler.waiting, true, .Relaxed)
		return
	}
	// Both of these are in one order with the watchdog's going to sleep, so either it sees this or this sees it asleep.
	intrinsics.atomic_store(&scheduler.waiting, false)
	if intrinsics.atomic_load(&watch.asleep) {
		sync.guard(&watch.lock)
		sync.atomic_cond_broadcast(&watch.wake)
	}
}

// Watches this thread's scheduler once it starts a task, and starts the watchdog with the first. Until then nothing here can be kept waiting.
@(private, cold)
watch_add :: #force_no_inline proc "contextless" () {
	if scheduler.watched do return
	scheduler.watched = true
	when ODIN_OS == .Linux do scheduler.tid = thread_number()
	sync.guard(&watch.lock)
	if !watch.started {
		watch.started = true
		watch.limit = watch_setting()
		if watch.limit > 0 && !watch_start() do watch.limit = 0
	}
	count := intrinsics.atomic_load(&watch.count)
	if watch.limit == 0 || count == WATCHED_MOST do return
	if core.sl_worker_thread do watch.workers += 1
	watch.worker[count] = core.sl_worker_thread ? watch.workers : 0
	watch.threads[count] = &scheduler
	intrinsics.atomic_store(&watch.count, count + 1)
	sync.atomic_cond_broadcast(&watch.wake)
}

// In a forked child, where neither the watchdog nor the other threads it watched are.
@(private)
watch_forget :: proc "contextless" () {
	watch.lock, watch.wake = {}, {}
	watch.started, watch.asleep = false, false
	watch.count, watch.workers = 0, 0
	scheduler.watched = false
}

// How long a scheduler may be held, in nanoseconds, or 0 to say nothing of it.
@(private = "file", cold)
watch_setting :: proc "contextless" () -> u64 {
	DEFAULT :: 1000 * MILLISECOND
	LONGEST :: 3_600_000 // an hour
	setting := libc.getenv("SLOPPY_WATCHDOG_MS")
	if setting == nil || len(setting) == 0 do return DEFAULT
	if libc.strncasecmp(setting, "off", 4) == 0 do return 0
	rest: [^]u8
	ms := i64(libc.strtol(setting, &rest, 10))
	if ms < 0 || rest[0] != 0 do return DEFAULT
	return u64(min(ms, LONGEST)) * MILLISECOND
}

@(private = "file", cold)
watch_start :: proc "contextless" () -> (started: bool) {
	all, previous: libc.sigset_t
	libc.sigfillset(&all)
	libc.pthread_sigmask(.SETMASK, &all, &previous)
	thread: libc.pthread_t
	started = libc.pthread_create(&thread, nil, watch_thread, nil) == .NONE
	if started do libc.pthread_detach(thread)
	libc.pthread_sigmask(.SETMASK, &previous, nil)
	return
}

@(private = "file", cold)
watch_thread :: proc "c" (_: rawptr) -> rawptr {
	// What each was like at the last look.
	seen: [WATCHED_MOST]struct {
		turns:       u32,
		known, said: bool,
		held:        u64,
	}
	period := watch.limit / 4
	last := clock(.MONOTONIC)
	quiet := 0 // looks in a row with every scheduler waiting
	for {
		if quiet >= 4 {
			watch_sleep()
			quiet = 0
			last = clock(.MONOTONIC)
		}
		pause := libc.timespec{libc.time_t(period / 1_000_000_000), i64(period % 1_000_000_000)}
		libc.nanosleep(&pause, nil) // this thread takes no signals, so it sleeps all of it
		now := clock(.MONOTONIC)
		gap := now - last
		last = now
		stopped := gap > period * 3
		all_waiting := true
		for s, i in watched() {
			was := &seen[i]
			turns := intrinsics.atomic_load_explicit(&s.turns, .Relaxed)
			waiting := intrinsics.atomic_load_explicit(&s.waiting, .Relaxed)
			all_waiting &&= waiting
			if was.said && (waiting || turns != was.turns) do say_back(watch.worker[i], was.held)
			if waiting || !was.known || turns != was.turns {
				was^ = {turns = turns, known = !waiting}
				continue
			}
			if stopped do continue
			was.held += gap
			if was.said || was.held < watch.limit || !others_waiting(s) do continue
			was.said = true
			say_held(s, watch.worker[i], was.held)
		}
		quiet = all_waiting ? quiet + 1 : 0
	}
}

@(private = "file")
watched :: proc "contextless" () -> []^Scheduler {
	return watch.threads[:intrinsics.atomic_load(&watch.count)]
}

// Until a scheduler stops waiting, if they still all are.
@(private = "file")
watch_sleep :: proc "contextless" () {
	sync.guard(&watch.lock)
	intrinsics.atomic_store(&watch.asleep, true)
	all_waiting := true
	for s in watched() do all_waiting &&= intrinsics.atomic_load(&s.waiting)
	if all_waiting do sync.atomic_cond_wait(&watch.wake, &watch.lock)
	intrinsics.atomic_store(&watch.asleep, false)
}

// Read from another thread without its knowing, so it can be out of date, which only decides whether there's anything to say.
@(private = "file", no_sanitize_thread)
others_waiting :: proc "contextless" (s: ^Scheduler) -> bool {
	return intrinsics.volatile_load(&s.run_head) != nil ||
		intrinsics.volatile_load(&s.sleepers) > 0 ||
		intrinsics.volatile_load(&s.fd_waiters) > 0 ||
		intrinsics.volatile_load(&s.pool_pending) > 0 ||
		intrinsics.volatile_load(&s.shared_waiters) > 0
}

@(private = "file", cold)
say_held :: proc "contextless" (s: ^Scheduler, worker: i32, held: u64) {
	text: [768]u8 = ---
	why: [256]u8 = ---
	task: [160]u8 = ---
	name: [24]u8 = ---
	place := intrinsics.atomic_load_explicit(&s.running_place, .Relaxed)
	if place != nil do libc.snprintf(raw_data(task[:]), len(task), "a task started at %s", place)
	else do libc.snprintf(raw_data(task[:]), len(task), "%s", worker == 0 ? cstring("`main`") : cstring("a task"))
	known := false
	when ODIN_OS == .Linux do known = why_held(s, why[:])
	if !known do libc.snprintf(raw_data(why[:]), len(why), "It's a loop that never waits, or C that blocks and isn't marked `blocking`")
	whole, tenth := seconds(held)
	length := libc.snprintf(
		raw_data(text[:]), len(text),
		"sloppy: %s has held %s for %llu.%llu s without giving way, so nothing else there has run. %s: `sloppy debug --pid %d` shows where. " +
		"SLOPPY_WATCHDOG_MS=off turns this off.\n",
		cstring(raw_data(task[:])), thread_name(worker, name[:]), whole, tenth, cstring(raw_data(why[:])), i32(libc.getpid()),
	)
	watch_say(text[:], length)
}

@(private = "file", cold)
say_back :: proc "contextless" (worker: i32, held: u64) {
	text: [96]u8 = ---
	name: [24]u8 = ---
	whole, tenth := seconds(held)
	watch_say(text[:], libc.snprintf(raw_data(text[:]), len(text), "sloppy: %s is back, after %llu.%llu s.\n", thread_name(worker, name[:]), whole, tenth))
}

// What a thread is called, by its worker's number, or 0 for the one `main` is on.
@(private = "file")
thread_name :: proc "contextless" (worker: i32, name: []u8) -> cstring {
	if worker == 0 do return "the main thread"
	libc.snprintf(raw_data(name), len(name), "worker thread %d", worker)
	return cstring(raw_data(name))
}

// `held` in whole seconds and tenths.
@(private = "file")
seconds :: proc "contextless" (held: u64) -> (whole, tenth: u64) {
	return held / 1_000_000_000, held / 100_000_000 % 10
}

@(private = "file")
watch_say :: proc "contextless" (text: []u8, length: i32) {
	if length > 0 && can_write(libc.STDERR_FILENO) do libc.write(libc.STDERR_FILENO, raw_data(text), uint(min(int(length), len(text) - 1)))
}
