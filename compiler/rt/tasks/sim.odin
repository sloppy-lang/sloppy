#+build linux, darwin
package tasks

import "../core"
import "../libc"

// A simulated test, `sim test "name" { }`.
//
// The clock is this one's, and only moves when no task can run, to the next timer. The seed picks which of the tasks that can run goes next. So the same seed
// gives the same run, and a minute's wait takes no time. It's the thread a test starts on: what a test sends to another core runs there on the real clock, and
// comes back when it does. Its network is in sim_net.odin.
//
// Only the program of a simulated test has any of it, which `core.SIM` says, so no other has a branch that asks whether it's in one.
@(thread_local = "localexec")
sim: struct {
	on:      bool,
	sockets: bool, // it has some, which is when the reactor has anything to say
	seed:    u64,
	state:   u64, // the random numbers'
	now:     u64, // never 0, which is how a deadline says there's none
	began:   u64,
	runs:    u64,
}

// Whether a simulated test is running, for a thread that isn't the test's own. It was set before anything could be sent to one.
sim_testing: bool

// What to do about a run that failed, before its seed is said. rt/any sets it where a program makes values with `any`. It's exported only so that it stays a
// variable: one that the whole runtime can be seen to set to a single procedure becomes a call of that procedure, in every program with a simulated test.
@(export = core.SIM)
sl_sim_failed_hook: proc "contextless" (test: Sim_Test, seed, took: u64)

// One whole run of a test, including its cleanup. Whether it passed.
Sim_Test :: #type proc "c" () -> bool

SIM_STARTS_AT :: 946_684_800_000_000_000 // `Now` at the start of each seed: the year 2000
SIM_SEEDS :: 100

// The next random number after `state`. SplitMix64: small, and the same numbers everywhere.
random_after :: proc "contextless" (state: ^u64) -> u64 {
	state^ += 0x9e3779b97f4a7c15
	z := state^
	z = (z ~ (z >> 30)) * 0xbf58476d1ce4e5b9
	z = (z ~ (z >> 27)) * 0x94d049bb133111eb
	return z ~ (z >> 31)
}

@(private)
sim_random :: proc "contextless" () -> u64 {
	return random_after(&sim.state)
}

// Which run this is, from 1 and different for each seed of each test, or 0 outside one. For `import std/random`, which seeds from the test's own numbers so
// that a seed gives the same ones each time.
@(export = core.SIM)
sl_sim_run :: proc "c" () -> u64 {
	return sim.on ? sim.runs : 0
}

@(export = core.SIM)
sl_sim_draw :: proc "c" () -> u64 {
	return sim_random()
}

// `Now` follows the clock, so what a test prints or stores is the same each time too.
@(private = "file")
sim_set_now :: proc "contextless" (now: u64) {
	sim.now = now
	core.sl_clock_hold(SIM_STARTS_AT + i64(sim.now - sim.began))
}

// What a simulated test's task waits on has to be a socket of the test's own, as nothing else is ready at the same time for the same seed.
@(private)
sim_waits_on :: proc "contextless" (fd: i32) {
	NOT_MADE_HERE :: "a simulated test can only wait on a socket of its own, and not on a pipe, another process or a descriptor it was handed: " +
		"make it a `test` without `sim`"
	if !sim_made(fd) do die(NOT_MADE_HERE)
	sim.sockets = true
}

// C holds the thread for so long, which takes no time. What's due by then comes after it, as it would.
@(private)
sim_hold :: proc "contextless" (ns: i64) {
	sim_set_now(sim.now + u64(max(ns, 0)))
}

// Takes one of the tasks that can run, whichever the seed says.
@(private = "file")
sim_take :: proc "contextless" () -> ^Task {
	count: u64
	for t := scheduler.run_head; t != nil; t = t.run_next do count += 1
	before: ^Task
	taken := scheduler.run_head
	skip := sim_random() % count // drawn once, where the end of a range is worked out again on each turn
	for _ in 0 ..< skip {
		before = taken
		taken = taken.run_next
	}
	if before != nil do before.run_next = taken.run_next
	else do scheduler.run_head = taken.run_next
	if scheduler.run_tail == taken do scheduler.run_tail = before
	return taken
}

// What `schedule` does in a simulated test.
@(private)
sim_schedule_next :: proc "contextless" (finishing: bool) {
	self := current_task
	for {
		// Its sockets are the system's, so the reactor knows which have changed, and it's asked without waiting: what's there to read is already there.
		if sim.sockets do reactor_wait(0)
		fire_timers(sim.now)
		if scheduler.deadlines != nil do sweep_deadlines(sim.now)
		if scheduler.run_head != nil {
			next := sim_take()
			next.runnable = false
			if next != self do switch_to(next, finishing)
			return
		}
		// What another core was sent is waited for where the clock stands, so a limit on it never runs out first: a task waiting on a shared channel, or on
		// `Task.wait()` or `parallelMap`, which are counted as the pool's. In a simulated test the pool's own calls are made where they are, so nothing else
		// is.
		if scheduler.shared_waiters > 0 || scheduler.pool_pending > 0 {
			reactor_init()
			reactor_wait(-1)
			continue
		}
		// Nothing can run, so the clock moves to the first thing anyone's waiting for: a timer, or the limit on a socket. `fire_timers` has left a live timer
		// at the front.
		next := scheduler.timer_count > 0 ? scheduler.timers[0].deadline : 0
		for t := scheduler.deadlines; t != nil; t = t.deadline_next {
			if next == 0 || t.fd_deadline < next do next = t.fd_deadline
		}
		if next == 0 do sim_stuck()
		if next > sim.now do sim_set_now(next)
	}
}

@(private, cold)
sim_stuck :: proc "contextless" () -> ! {
	why: [160]u8 = ---
	libc.snprintf(raw_data(why[:]), len(why), "deadlock in a simulated test, with seed %llu: every task is waiting, and nothing can wake them", sim.seed)
	die(cstring(raw_data(why[:])))
}

// Runs a `sim test` once for each seed until one fails, and says which one. It's SIM_SEEDS seeds from 1, or SLOPPY_SIM_SEEDS of them, or only SLOPPY_SIM_SEED
// (`sloppy test`'s `--seeds` and `--seed`).
@(export = core.SIM)
sl_sim_test :: proc "c" (test: Sim_Test) -> bool {
	if core.sl_worker_thread do die("a simulated test has to start on the program's first thread")
	first, count: u64 = 1, SIM_SEEDS
	if only := libc.getenv("SLOPPY_SIM_SEED"); only != nil do first, count = libc.strtoull(only, nil, 10), 1
	else if many := libc.getenv("SLOPPY_SIM_SEEDS"); many != nil do count = max(libc.strtoull(many, nil, 10), 1)
	for seed := first; seed - first < count; seed += 1 {
		if sim_test_seed(test, seed) do continue
		libc.fflush(libc.stdout)
		libc.fprintf(libc.stderr, "a simulated test failed with seed %llu: `sloppy test --seed %llu` runs only that one\n", seed, seed)
		return false
	}
	return true
}

// One run of it. rt/any runs a failing one again with this, in a process of its own.
sim_test_seed :: proc "contextless" (test: Sim_Test, seed: u64) -> (passed: bool) {
	sim.on, sim_testing = true, true
	sim.runs += 1
	sim.seed, sim.state = seed, seed
	sim.sockets = false
	sim_net_clear()
	sim.now = max(sim.now, 1_000_000_000)
	sim.began = sim.now
	sim_set_now(sim.now)
	started := clock(.MONOTONIC)
	passed = test()
	if !passed && sl_sim_failed_hook != nil do sl_sim_failed_hook(test, seed, clock(.MONOTONIC) - started)
	sim.on, sim_testing = false, false
	core.sl_clock_release()
	return
}
