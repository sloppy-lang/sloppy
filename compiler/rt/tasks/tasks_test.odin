#+build !wasi
package tasks

import "base:intrinsics"
import "core:sync"
import "core:sys/posix"
import "core:testing"

import "../abi"
import "../core"
import "../libc"

// Each of these runs on a thread of the test runner's, which has a scheduler of its own. What the tasks did is kept as letters, in order, with a `!` for what
// shouldn't have been.
@(private = "file")
Said :: struct {
	bytes: [1024]u8,
	count: int,
}

@(private = "file")
say :: proc "contextless" (said: ^Said, what: u8) {
	said.bytes[said.count] = what
	said.count += 1
}

@(private = "file")
text :: proc(said: ^Said) -> string {
	return string(said.bytes[:said.count])
}

// A closure that `does` something with what it's given here.
@(private = "file")
Work :: struct {
	using closure: abi.Closure,
	does:          proc "contextless" (w: ^Work),
	said:          ^Said,
	n:             int,
	channel:       ^Channel,
	fd:            i32,
	meet:          ^sync.Barrier,
	sema:          ^sync.Sema,
	stop:          ^bool,
	scope:         ^Scope,
	cancel:        ^Cancel,
	inner:         ^abi.Closure, // what it runs under `cancel`
	data:          rawptr,
}

@(private = "file")
work :: proc "contextless" (given: Work) -> ^abi.Closure {
	w := (^Work)(core.sl_alloc(size_of(Work), nil))
	object := w.object
	w^ = given
	w.object = object
	w.fn.value = rawptr(proc "c" (w: ^Work) {w.does(w)})
	return w
}

// What this thread does once nothing here can run, as what has the collector of cycles look for some does in a program.
@(private = "file", thread_local)
once_idle: ^Work

// A thread that runs tasks doesn't end in a program, but the test runner's do. So a test gives back what its scheduler would have kept, and the signal stack,
// which AddressSanitizer would free.
@(private)
begin :: proc(t: ^testing.T) {
	@(static) once: sync.Once
	sync.once_do(&once, proc "contextless" () { // what a program's first thread does before there's another
		sl_tasks_use()
		signals_init()
		first_core_begins()
		core.sl_idle_hook = proc "c" (elsewhere: abi.Run_Elsewhere) -> i64 {
			if once_idle != nil do elsewhere(proc "c" (arg: rawptr) {(^Work)(arg).does((^Work)(arg))}, once_idle)
			once_idle = nil
			return -1
		}
	})
	current_task = &scheduler.own
	scheduler.watched = true // as far as the watchdog's told, which would go on reading this after the thread has ended
	testing.cleanup(t, proc(_: rawptr) {
		none := libc.stack_t{ss_flags = {.DISABLE}}
		libc.sigaltstack(&none, nil)
		fire_timers(max(u64)) // which lets go of those that were stopped
		libc.free(raw_data(scheduler.timers))
		libc.free(raw_data(scheduler.fds))
		libc.free(core.sl_share_work.items)
		scheduler.timers, scheduler.fds, core.sl_share_work = nil, nil, {}
	}, nil)
}

// With a `drop` like the one that the compiler makes for each type of channel.
@(private)
channel_of_bytes :: proc "contextless" (capacity: i64) -> ^Channel {
	return sl_chan_new(capacity, size_of(u8), proc "c" (c: ^abi.Object) {
		item: u8
		for sl_chan_pop((^Channel)(c), &item) {}
	})
}

// The pool is the whole process's, so the tests that use it take turns. Otherwise one that finds out what happens with nothing else going on never does.
@(private = "file")
on_the_pool: sync.Mutex

@(private = "file")
nothing :: proc "c" (_: rawptr) {}

// Waits for another thread without going to sleep, as long as that one seems to be running too.
@(private = "file")
spin_until :: proc "contextless" (n: ^int, least: int) {
	for turns := 0; intrinsics.atomic_load(n) < least; turns += 1 {
		intrinsics.cpu_relax()
		if turns > 10_000 do libc.nanosleep(&libc.timespec{0, 20_000}, nil)
	}
}

@(private = "file")
spawn :: proc "contextless" (s: ^Scope, given: Work) {
	sl_scope_spawn(s, work(given))
}

@(private = "file")
end :: proc "contextless" (s: ^Scope) {
	sl_scope_end(s, false)
	core.release(s)
}

SOON :: 20_000_000
NEVER :: 600_000_000_000 // long enough that a test which waits for it has failed

@(test)
tasks_take_turns :: proc(t: ^testing.T) {
	begin(t)
	said: Said
	s := sl_scope_new()
	for name in "abc" do spawn(s, {said = &said, n = int(name), does = proc "contextless" (w: ^Work) {
		for _ in 0 ..< 3 {
			say(w.said, u8(w.n))
			sl_yield()
		}
	}})
	say(&said, '.') // one that's started waits for its turn
	end(s)
	testing.expect_value(t, text(&said), ".abcabcabc")
	testing.expect_value(t, sl_tasks_finish(), false)
}

// An item wakes it, and then the limit on its wait runs out, before it has had its turn.
@(test)
a_task_that_is_woken_twice_has_one_turn :: proc(t: ^testing.T) {
	begin(t)
	said: Said
	c := channel_of_bytes(1)
	defer core.release(c)
	s := sl_scope_new()
	spawn(s, {said = &said, channel = c, does = proc "contextless" (w: ^Work) {
		item: u8
		say(w.said, sl_chan_recv_within(w.channel, &item, NEVER) ? item : '!')
	}})
	sl_yield() // it waits
	item := u8('x')
	testing.expect(t, sl_chan_send(c, &item))
	for name in "abc" do spawn(s, {said = &said, n = int(name), does = proc "contextless" (w: ^Work) {say(w.said, u8(w.n))}}) // behind it
	fire_timers(max(u64))
	end(s)
	testing.expect_value(t, text(&said), "xabc")
}

// Between two frames, whatever can run has its turn, but for no longer than a frame can spare, and the loop hears when to come back.
@(test)
a_frame_loop_has_tasks_run_and_gets_its_turn_back :: proc(t: ^testing.T) {
	begin(t)
	due: i64
	reactor: i32
	testing.expect_value(t, frame_tasks(0, &due, &reactor), 0)
	testing.expect_value(t, due, -1)
	stop := false
	s := sl_scope_new()
	spawn(s, {stop = &stop, does = proc "contextless" (w: ^Work) {
		until := sl_deadline_ns(NEVER / 120)
		for !w.stop^ && sl_now_ns() < until do sl_yield()
	}})
	testing.expect_value(t, frame_tasks(0, &due, &reactor), 1)
	testing.expect_value(t, due, 0) // that one can go on
	testing.expect_value(t, s.active, 1)
	stop = true
	spawn(s, {does = proc "contextless" (w: ^Work) {sl_sleep_ns(NEVER)}})
	testing.expect_value(t, frame_tasks(0, &due, &reactor), 1)
	testing.expect_value(t, s.active, 1)
	testing.expect(t, due > NEVER / 1_000_000 / 2 && due <= NEVER / 1_000_000 + 1)
	sl_scope_cancel(s)
	end(s)
}

// With hours between them, so it's the same however busy the machine is. Enough are stopped early that the list is cleared out on the way.
@(test)
timers_go_off_in_order :: proc(t: ^testing.T) {
	begin(t)
	COUNT :: 300
	HOUR :: 3_600_000_000_000
	hours :: proc(i: int) -> int {return 1 + i * 37 % COUNT}
	tasks := make([]Task, COUNT)
	defer delete(tasks)
	for &task, i in tasks {
		task.wait = .Sleep
		timer_start(&task, i64(hours(i)) * HOUR)
	}
	for &task, i in tasks do if i % 3 != 0 do timer_stop(&task)
	testing.expect(t, sl_timers_pending() < COUNT)

	fire_timers(sl_now_ns() + COUNT / 2 * HOUR + HOUR / 2)
	fired, last := 0, 0
	for task := scheduler.run_head; task != nil; task = task.run_next {
		i := (int(uintptr(task)) - int(uintptr(raw_data(tasks)))) / size_of(Task)
		testing.expect_value(t, i % 3, 0)
		testing.expect(t, hours(i) > last)
		last = hours(i)
		fired += 1
	}
	testing.expect_value(t, fired, COUNT / 2 / 3)
	scheduler.run_head, scheduler.run_tail = nil, nil
	for &task in tasks do timer_stop(&task)
	fire_timers(max(u64))
	testing.expect_value(t, sl_timers_pending(), 0)
}

@(test)
a_channel_serves_whoever_came_first :: proc(t: ^testing.T) {
	begin(t)
	said: Said
	c := channel_of_bytes(2)
	defer core.release(c)
	s := sl_scope_new()
	for name in "abc" do spawn(s, {said = &said, n = int(name), channel = c, does = proc "contextless" (w: ^Work) {
		got: u8
		for sl_chan_recv(w.channel, &got) {
			say(w.said, u8(w.n))
			say(w.said, got)
		}
	}})
	sl_yield() // so that all three wait
	for n in "123456" {
		item := u8(n)
		if !sl_chan_send(c, &item) do say(&said, '!')
	}
	sl_chan_close(c)
	end(s)
	testing.expect_value(t, text(&said)[:6], "a1b2c3")
	testing.expect_value(t, said.count, 2 * 6) // each got to one of them, and once it's closed and empty, no more come
}

// The second is stopped, and has its turn after the first was promised the item and before it takes it. It has nothing to pass on to the third.
@(test)
an_item_is_promised_to_one :: proc(t: ^testing.T) {
	begin(t)
	said: Said
	c := channel_of_bytes(2)
	defer core.release(c)
	s, stopped := sl_scope_new(), sl_scope_new()
	for name in "abc" do spawn(name == 'b' ? stopped : s, {said = &said, n = int(name), channel = c, does = proc "contextless" (w: ^Work) {
		item := u8('-')
		sl_chan_recv(w.channel, &item)
		say(w.said, u8(w.n))
		say(w.said, item)
	}})
	sl_yield()
	sl_scope_cancel(stopped)
	for n in "12" {
		item := u8(n)
		testing.expect(t, sl_chan_send(c, &item))
		for _ in 0 ..< 3 do sl_yield()
	}
	end(s)
	end(stopped)
	testing.expect_value(t, text(&said), "b-a1c2")
}

@(test)
a_panic_cancels_the_rest_and_comes_out_of_the_scope :: proc(t: ^testing.T) {
	begin(t)
	said: Said
	c := channel_of_bytes(1)
	defer core.release(c)
	s := sl_scope_new()
	spawn(s, {said = &said, does = proc "contextless" (w: ^Work) {
		sl_sleep_ns(NEVER)
		say(w.said, sl_unwinding == .Cancel ? 's' : '!')
	}})
	spawn(s, {said = &said, channel = c, does = proc "contextless" (w: ^Work) {
		item: u8
		got := sl_chan_recv(w.channel, &item)
		say(w.said, !got && sl_unwinding == .Cancel ? 'c' : '!')
	}})
	spawn(s, {said = &said, does = proc "contextless" (w: ^Work) {
		say(w.said, 'p')
		sl_panic_quiet(nil, "it failed")
	}})
	end(s)
	testing.expect_value(t, text(&said), "pcs") // whoever was started last is told first
	testing.expect_value(t, sl_unwinding, abi.Unwinding.Panic)
	why := sl_take_panic()
	defer core.release(why)
	testing.expect_value(t, string(why.bytes[:why.len]), "it failed")
	testing.expect_value(t, sl_unwinding, abi.Unwinding.None)
}

@(test)
what_a_scope_was_given_for_its_end_runs_before_it_waits :: proc(t: ^testing.T) {
	begin(t)
	said: Said
	later :: proc(s: ^Scope, said: ^Said, what: int) {
		sl_scope_on_end(s, work({said = said, n = what, does = proc "contextless" (w: ^Work) {say(w.said, u8(w.n))}}))
	}
	s := sl_scope_new()
	for name in "abc" do later(s, &said, int(name))
	spawn(s, {said = &said, does = proc "contextless" (w: ^Work) {
		sl_yield()
		say(w.said, '.')
	}})
	end(s)
	testing.expect_value(t, text(&said), "cba.") // the last first
	never_ended := sl_scope_new()
	later(never_ended, &said, '!')
	core.release(never_ended)
	testing.expect_value(t, said.count, 4)
}

// What a thread here and one on another core each do once a round. Whoever came first waits a little longer the next time, so after a few rounds both come at
// the same moment, give or take a few nanoseconds, on any machine and in any build. That's where a lock or an order that isn't there is missed.
@(private = "file")
Meeting :: struct {
	before, here: proc "contextless" (m: ^Meeting),
	there:        proc "contextless" (m: ^Meeting),
	after:        proc "contextless" (m: ^Meeting) -> (here_first: bool), // once both are done
	round, done:  int, // which round has begun, and which the one on the other core has done its part of
	delay:        int, // how much longer that one waits, or this one if it's less than 0
	missed:       int,
	channel:      ^Channel,
	to:           ^Scheduler,
	turns:        u32,
	over:         bool,
}

// With three other cores in turn, for 40 ms at most each, as two threads that the system has put on the same processor don't get far.
@(private = "file")
meet :: proc "contextless" (m: ^Meeting) {
	ROUNDS :: 3000
	wait_out :: proc "contextless" (delay: int) {
		for _ in 0 ..< delay do _ = intrinsics.volatile_load(&current_task)
	}
	for on in 1 ..= min(3, sl_usable_cpus()) {
		m.round, m.done, m.delay = 0, 0, 0
		s := sl_scope_new()
		core.release(sl_parallel_start(s, work({data = m, does = proc "contextless" (w: ^Work) {
			m := (^Meeting)(w.data)
			for round := 1; ; round += 1 {
				spin_until(&m.round, round)
				if intrinsics.atomic_load(&m.round) > ROUNDS do return
				wait_out(m.delay)
				m.there(m)
				intrinsics.atomic_store(&m.done, round)
			}
		}}), on))
		until := sl_deadline_ns(2 * SOON)
		for round := 1; round <= ROUNDS && sl_now_ns() < until; round += 1 {
			m.before(m)
			intrinsics.atomic_store(&m.round, round)
			wait_out(-m.delay)
			m.here(m)
			spin_until(&m.done, round)
			m.delay += m.after(m) ? -5 : 5
		}
		intrinsics.atomic_store(&m.round, ROUNDS + 1)
		end(s)
	}
}

// One that's closed on another core just as a task here comes to wait on it. Whoever closes it finds the task on its list, or the task finds it closed.
@(test)
closing_and_waiting_do_not_miss_each_other :: proc(t: ^testing.T) {
	begin(t)
	m := Meeting {
		channel = channel_of_bytes(1),
		before = proc "contextless" (m: ^Meeting) {
			m.channel.closed = false
			m.turns = scheduler.turns
		},
		here = proc "contextless" (m: ^Meeting) {
			item: u8
			sl_chan_recv_within(m.channel, &item, NEVER)
		},
		there = proc "contextless" (m: ^Meeting) {sl_chan_close(m.channel)},
		after = proc "contextless" (m: ^Meeting) -> bool {return scheduler.turns != m.turns}, // it had to wait
	}
	defer core.release(m.channel)
	m.channel.flags += {.Shared}
	s := sl_scope_new()
	spawn(s, {data = &m, does = proc "contextless" (w: ^Work) { // takes what the other core sends, so that this thread never sleeps
		m := (^Meeting)(w.data)
		for !m.over {
			closed := intrinsics.atomic_load(&m.done) == m.round
			collect_done()
			if closed && scheduler.run_head == nil && scheduler.shared_waiters > 0 {
				m.missed += 1
				fire_timers(max(u64))
			}
			sl_yield()
		}
	}})
	meet(&m)
	m.over = true
	end(s)
	testing.expect_value(t, m.missed, 0)
}

// Another core sends this one something while it takes what there is. If it isn't taken with the rest, it has a wake on its way, as nothing else would have
// this look again.
@(test)
what_comes_while_it_looks_has_a_wake :: proc(t: ^testing.T) {
	begin(t)
	wake_listen()
	m := Meeting {
		to = &scheduler,
		before = proc "contextless" (m: ^Meeting) {
			collect_done()
			intrinsics.atomic_store(&scheduler.wake_pending, true) // as if something had come, so that the other core counts on the wake for that
		},
		here = proc "contextless" (m: ^Meeting) {collect_done()},
		there = proc "contextless" (m: ^Meeting) {post(m.to, Wake_Fd{fd = -1})}, // which wakes nobody
		after = proc "contextless" (m: ^Meeting) -> (left: bool) {
			left = intrinsics.atomic_load(&scheduler.inbox) != nil
			if left && !intrinsics.atomic_load(&scheduler.wake_pending) do m.missed += 1
			return
		},
	}
	meet(&m)
	testing.expect_value(t, m.missed, 0)
}

// What's in a `defer` of a cancelled task isn't cancelled itself: not the tasks that it starts, and not C that asks. What comes after it is.
@(test)
a_cleanup_is_not_cut_short :: proc(t: ^testing.T) {
	begin(t)
	sync.guard(&on_the_pool)
	said: Said
	s := sl_scope_new()
	sl_scope_cancel(s)
	spawn(s, {said = &said, does = proc "contextless" (w: ^Work) {
		asks :: proc "c" (arg: rawptr) {say((^Said)(arg), sl_cancelled() ? 's' : 'g')}
		saved := sl_defer_begin()
		still := work({does = proc "contextless" (w: ^Work) {}})
		sl_hold_still(still) // as an `Atom`'s `update` does, and it's still in the `defer` after that
		core.release(still)
		inner := sl_scope_new()
		spawn(inner, {said = w.said, does = proc "contextless" (w: ^Work) {
			sl_yield()
			say(w.said, sl_unwinding == .None ? 't' : '!')
		}})
		end(inner)
		sl_blocking_extern(asks, w.said)
		sl_defer_end(saved)
		say(w.said, sl_unwinding == .None ? '.' : '!')
		sl_blocking_extern(asks, w.said)
		say(w.said, sl_unwinding == .Cancel ? 'c' : '!')
	}})
	end(s)
	testing.expect_value(t, text(&said), "tg.sc")
}

// It's cancelled while it runs, so it isn't woken out of anything, and comes to the end of a scope of its own without having waited since.
@(test)
a_cancelled_task_takes_its_own_scope_with_it :: proc(t: ^testing.T) {
	begin(t)
	said: Said
	s := sl_scope_new()
	spawn(s, {said = &said, scope = s, does = proc "contextless" (w: ^Work) {
		inner := sl_scope_new()
		spawn(inner, {said = w.said, does = proc "contextless" (w: ^Work) {
			sl_sleep_ns(NEVER)
			say(w.said, sl_unwinding == .Cancel ? 'i' : '!')
		}})
		sl_scope_cancel(w.scope)
		end(inner)
		say(w.said, sl_unwinding == .Cancel ? 'o' : '!')
	}})
	end(s)
	testing.expect_value(t, text(&said), "io")
}

// A run stops what it's told to, and no more than that: where the one around it was stopped too, it goes on unwinding to there.
@(test)
a_run_leaves_what_an_outer_one_stopped :: proc(t: ^testing.T) {
	begin(t)
	said: Said
	outer, inner := sl_cancel_new(-1), sl_cancel_new(-1)
	defer core.release(outer)
	defer core.release(inner)
	waits := work({does = proc "contextless" (w: ^Work) {sl_sleep_ns(NEVER)}})
	defer core.release(waits)
	runs := work({said = &said, cancel = inner, inner = waits, does = proc "contextless" (w: ^Work) {
		say(w.said, sl_cancel_run(w.cancel, w.inner) == .Live && sl_unwinding == .Cancel ? 'i' : '!')
	}})
	defer core.release(runs)
	s := sl_scope_new()
	for c in ([]^Cancel{inner, outer}) do spawn(s, {cancel = c, does = proc "contextless" (w: ^Work) {sl_cancel_cancel(w.cancel)}})
	testing.expect_value(t, sl_cancel_run(outer, runs), abi.Cancel_State.Cancelled)
	testing.expect_value(t, text(&said), "i")
	testing.expect_value(t, sl_unwinding, abi.Unwinding.None)
	end(s)
}

// A `Cancel` that several cores have runs under, which come and go on its one list.
@(test)
runs_on_several_cores_share_a_list :: proc(t: ^testing.T) {
	begin(t)
	c := sl_cancel_new(-1)
	defer core.release(c)
	c.flags += {.Shared}
	empty := work({does = proc "contextless" (w: ^Work) {}})
	defer core.release(empty)
	s := sl_scope_new()
	for _ in 0 ..< 3 do core.release(sl_parallel_start(s, work({cancel = c, inner = empty, does = proc "contextless" (w: ^Work) {
		for _ in 0 ..< 30_000 do sl_cancel_run(w.cancel, w.inner)
	}}), -1))
	end(s)
	testing.expect(t, c.runs == nil)
}

// A fixture's scope ends with its last task, and the limit on that is over then. Where a task's own time and the limit run out together, the task has its turn.
@(test)
a_limit_on_a_scope_goes_with_it_and_gives_way_to_a_tie :: proc(t: ^testing.T) {
	begin(t)
	said: Said
	s := sl_scope_new()
	spawn(s, {said = &said, does = proc "contextless" (w: ^Work) {
		sl_yield()
		say(w.said, 'a')
	}})
	testing.expect_value(t, sl_scope_end_within(s, false, NEVER, "first"), abi.Scope_End.Ended)
	testing.expect_value(t, scheduler.sleepers, 0)
	core.release(s)

	s = sl_scope_new()
	spawn(s, {said = &said, does = proc "contextless" (w: ^Work) {
		sl_sleep_ns(NEVER)
		say(w.said, sl_unwinding == .None ? 'b' : '!')
	}})
	spawn(s, {does = proc "contextless" (w: ^Work) {fire_timers(max(u64))}})
	testing.expect_value(t, sl_scope_end_within(s, false, NEVER, "second"), abi.Scope_End.Ended)
	testing.expect_value(t, text(&said), "ab")
	core.release(s)
}

@(test)
a_deadline_stops_what_runs_under_it_and_no_more :: proc(t: ^testing.T) {
	begin(t)
	said: Said
	c := sl_cancel_new(SOON)
	defer core.release(c)
	under := work({said = &said, does = proc "contextless" (w: ^Work) {
		s := sl_scope_new()
		spawn(s, {said = w.said, does = proc "contextless" (w: ^Work) {
			sl_sleep_ns(NEVER)
			say(w.said, sl_unwinding == .Cancel ? 't' : '!')
		}})
		end(s)
		say(w.said, sl_unwinding == .Cancel ? 's' : '!')
	}})
	defer core.release(under)
	testing.expect_value(t, sl_cancel_run(c, under), abi.Cancel_State.Timed_Out)
	testing.expect_value(t, text(&said), "ts")
	testing.expect_value(t, sl_unwinding, abi.Unwinding.None)
}

@(test)
a_descriptor_wakes_who_waits_for_it :: proc(t: ^testing.T) {
	begin(t)
	ends: [2]libc.FD
	if !testing.expect_value(t, libc.pipe(&ends), libc.result.OK) do return
	for end in ends do libc.fcntl(end, .SETFL, libc.O_Flags{.NONBLOCK})
	reader := i32(ends[0])
	sl_fd_register(reader)
	testing.expect_value(t, sl_fd_wait(reader, false, sl_deadline_ns(SOON)), abi.Fd_Wait.Timeout)
	testing.expect(t, !scheduler.waiting) // so the watchdog sees what holds it from here on
	s := sl_scope_new()
	spawn(s, {fd = i32(ends[1]), does = proc "contextless" (w: ^Work) {
		byte := u8('x')
		libc.write(libc.FD(w.fd), &byte, 1)
	}})
	testing.expect_value(t, sl_fd_wait(reader, false, sl_deadline_ns(NEVER)), abi.Fd_Wait.Ready)
	end(s)

	// Limits on descriptors are only looked at now and then, and one that's sooner than that brings it forward.
	scheduler.next_sweep = sl_deadline_ns(NEVER)
	s = sl_scope_new()
	spawn(s, {fd = reader, does = proc "contextless" (w: ^Work) {sl_fd_wait(w.fd, false, sl_deadline_ns(SOON))}})
	sl_yield()
	testing.expect(t, soonest(sl_now_ns()) <= SOON / 1_000_000 + 1)
	scheduler.next_sweep = 0
	end(s)
	sl_fd_forget(reader)
	for end in ends do libc.close(end)
}

// As long as another process has a copy of a descriptor that's been closed here, the system goes on saying what happens to it, under a number that's something
// else's by then.
@(test)
a_closed_descriptor_says_nothing_of_the_next :: proc(t: ^testing.T) {
	begin(t)
	old, next: [2]libc.FD
	if !testing.expect(t, libc.pipe(&old) == .OK && libc.pipe(&next) == .OK) do return
	reader := i32(old[0])
	sl_fd_register(reader)
	copied := libc.dup(old[0])
	sl_fd_forget(reader)
	libc.dup2(next[0], old[0]) // closes it, and makes its number the next one's before another thread can have it
	sl_fd_register(reader)
	libc.close(old[1]) // hangs up on what only `copied` still reads
	testing.expect_value(t, sl_fd_wait(reader, false, sl_deadline_ns(SOON)), abi.Fd_Wait.Timeout)
	libc.close(next[1])
	testing.expect_value(t, sl_fd_wait(reader, false, sl_deadline_ns(NEVER)), abi.Fd_Wait.Ready)
	sl_fd_forget(reader)
	for fd in ([?]libc.FD{old[0], copied, next[0]}) do libc.close(fd)
}

// The reactor says once that the other end has gone, so whoever waits again after that is told at once.
@(test)
who_has_hung_up_is_not_waited_for :: proc(t: ^testing.T) {
	begin(t)
	ends: [2]libc.FD
	if !testing.expect_value(t, libc.pipe(&ends), libc.result.OK) do return
	defer libc.close(ends[0])
	reader := i32(ends[0])
	sl_fd_register(reader)
	byte := u8('x')
	libc.write(ends[1], &byte, 1)
	libc.close(ends[1])
	for _ in 0 ..< 3 do testing.expect_value(t, sl_fd_wait(reader, false, sl_deadline_ns(NEVER / 120)), abi.Fd_Wait.Ready)
	sl_fd_forget(reader)
}

@(test)
what_blocks_holds_up_no_one :: proc(t: ^testing.T) {
	begin(t)
	sync.guard(&on_the_pool)
	ends: [2]libc.FD
	if !testing.expect_value(t, libc.pipe(&ends), libc.result.OK) do return
	defer for end in ends do libc.close(end)
	said: Said
	s := sl_scope_new()
	for _ in 0 ..< 3 do spawn(s, {said = &said, fd = i32(ends[0]), does = proc "contextless" (w: ^Work) {
		sl_blocking(proc "c" (arg: rawptr) {
			w := (^Work)(arg)
			byte: u8
			w.n = libc.read(libc.FD(w.fd), &byte, 1)
		}, w)
		say(w.said, w.n == 1 ? 'b' : '!')
	}})
	spawn(s, {said = &said, fd = i32(ends[1]), does = proc "contextless" (w: ^Work) {
		for _ in 0 ..< 3 {
			sl_yield()
			say(w.said, '.')
		}
		libc.write(libc.FD(w.fd), raw_data(string("xyz")), 3) // what the others wait for
	}})
	end(s)
	testing.expect_value(t, text(&said), "...bbb")
}

@(test)
a_call_goes_on_without_whoever_left_it :: proc(t: ^testing.T) {
	begin(t)
	sync.guard(&on_the_pool)
	Call :: struct {
		goes_on, dropped: sync.Sema,
		runs, drops:      int,
	}
	run :: proc "c" (arg: rawptr) {
		call := (^Call)(arg)
		sync.sema_wait(&call.goes_on)
		call.runs += 1
	}
	drop :: proc "c" (arg: rawptr) {
		call := (^Call)(arg)
		call.drops += 1
		sync.sema_post(&call.dropped)
	}
	call: Call
	failed: bool
	testing.expect_value(t, sl_blocking_until(run, drop, &call, sl_deadline_ns(SOON), &failed), abi.Fd_Wait.Timeout)
	sync.sema_post(&call.goes_on)
	sync.sema_wait(&call.dropped)
	sync.sema_post(&call.goes_on)
	testing.expect_value(t, sl_blocking_until(run, drop, &call, sl_deadline_ns(NEVER), &failed), abi.Fd_Wait.Ready)
	testing.expect_value(t, call.runs, 2)
	testing.expect_value(t, call.drops, 1) // whoever waited until it was done has its argument back
	testing.expect_value(t, failed, false)
}

// With more tasks than threads, jobs are added while the threads are on their way to sleep, being woken, and back from the one before. One that no thread was
// told of would keep this waiting for good.
@(test)
no_job_is_forgotten :: proc(t: ^testing.T) {
	begin(t)
	sync.guard(&on_the_pool)
	said: Said
	until := sl_deadline_ns(5 * SOON)
	s := sl_scope_new()
	for _ in 0 ..< 16 do spawn(s, {said = &said, data = &until, does = proc "contextless" (w: ^Work) {
		calls := 0
		for ; sl_now_ns() < (^u64)(w.data)^; calls += 1 do sl_blocking(proc "c" (arg: rawptr) {(^Work)(arg).n += 1}, w)
		say(w.said, w.n == calls ? '.' : '!')
	}})
	end(s)
	testing.expect_value(t, text(&said), "................")
}

// Calls that each wait until all of them are running take two more threads than there are. Nothing's added meanwhile that would have the pool look, so whoever
// waits for them has to. Then it may have one more, and more calls than that wait for a thread.
@(test)
the_pool_grows_while_its_threads_are_held :: proc(t: ^testing.T) {
	begin(t)
	may_have_more :: proc(by: int) -> (before: int) {
		sync.guard(&pool.lock)
		before = pool.most
		pool.most = pool.threads + by
		return
	}
	sync.guard(&on_the_pool)
	sl_blocking(nothing, nil) // which starts it
	before := may_have_more(2)
	defer if sync.guard(&pool.lock) do pool.most = max(before, pool.threads)
	said: Said
	meet: sync.Barrier
	sync.barrier_init(&meet, pool.most)
	s := sl_scope_new()
	for _ in 0 ..< pool.most do spawn(s, {said = &said, meet = &meet, does = proc "contextless" (w: ^Work) {
		for _ in 0 ..< 30 do sl_blocking(proc "c" (arg: rawptr) {sync.barrier_wait((^Work)(arg).meet)}, w)
		say(w.said, '.')
	}})
	end(s)
	testing.expect_value(t, said.count, pool.most)

	may_have_more(1)
	calls := pool.most + 4
	go_on: sync.Sema
	s = sl_scope_new()
	for _ in 0 ..< calls do spawn(s, {sema = &go_on, does = proc "contextless" (w: ^Work) {
		sl_blocking(proc "c" (arg: rawptr) {sync.sema_wait((^Work)(arg).sema)}, w)
	}})
	for pool.threads < pool.most do sl_sleep_ns(SOON / 20)
	testing.expect_value(t, pool.threads, pool.most)
	sync.sema_post(&go_on, calls)
	end(s)
}

// With a task that waits for a time, for another core or for a descriptor, a call that blocks would hold it up.
@(test)
a_call_is_made_in_place_where_it_holds_up_no_one :: proc(t: ^testing.T) {
	begin(t)
	goes_to_the_pool :: proc() -> (so: bool) {
		sl_blocking_fs(nil, &so)
		return
	}
	ends: [2]libc.FD
	if !testing.expect_value(t, libc.pipe(&ends), libc.result.OK) do return
	defer for end in ends do libc.close(end)
	sl_fd_register(i32(ends[0]))
	c := channel_of_bytes(1)
	defer core.release(c)
	c.flags += {.Shared} // as if it had gone to another core
	waits := [?]proc "contextless" (w: ^Work) {
		proc "contextless" (w: ^Work) {sl_sleep_ns(NEVER)},
		proc "contextless" (w: ^Work) {
			item: u8
			sl_chan_recv(w.channel, &item)
		},
		proc "contextless" (w: ^Work) {sl_fd_wait(w.fd, false, 0)},
	}
	for does in waits {
		testing.expect(t, !goes_to_the_pool())
		s := sl_scope_new()
		spawn(s, {does = does, channel = c, fd = i32(ends[0])})
		sl_yield()
		testing.expect(t, goes_to_the_pool())
		sl_scope_cancel(s)
		end(s)
	}
	testing.expect(t, !goes_to_the_pool())
	sl_fd_forget(i32(ends[0]))
}

// What looks for something to do while nothing can run starts it from whoever's the last to give way. Here that's a task that has ended, whose `TaskLocal`
// frames are gone.
@(test)
what_is_started_while_idle_has_nobodys_locals :: proc(t: ^testing.T) {
	begin(t)
	said: Said
	c := channel_of_bytes(1)
	defer core.release(c)
	sends := work({said = &said, channel = c, does = proc "contextless" (w: ^Work) {
		say(w.said, sl_task_locals() == nil ? 'i' : '!')
		item := u8('x')
		sl_chan_send(w.channel, &item)
	}})
	defer core.release(sends)
	once_idle = (^Work)(sends)
	s := sl_scope_new()
	spawn(s, {said = &said, channel = c, does = proc "contextless" (w: ^Work) {
		item: u8
		say(w.said, sl_chan_recv_within(w.channel, &item, NEVER) ? item : '!')
	}})
	spawn(s, {does = proc "contextless" (w: ^Work) {sl_task_set_locals((^abi.Object)(core.sl_alloc(size_of(abi.Object), nil)))}})
	end(s)
	testing.expect_value(t, text(&said), "ix")
}

// The time is what this says it is.
@(test)
a_stack_that_is_not_used_gives_its_pages_back :: proc(t: ^testing.T) {
	begin(t)
	signals_init()
	now := sl_now_ns()
	scheduler.stacks_looked_at = 0
	for _ in 0 ..< 2 { // and again once it's been used again
		stack := stack_get()
		lowest := &usable(stack)[0]
		lowest^ = 1
		stack_put(stack)
		testing.expect(t, stacks_idle(now) > 0)
		testing.expect(t, stacks_idle(now + 500 * MILLISECOND) > 0)
		testing.expect_value(t, lowest^, 1)
		now += 1000 * MILLISECOND
		testing.expect_value(t, stacks_idle(now), -1)
		testing.expect_value(t, lowest^, 0)
	}
}

@(test)
all_who_wait_for_a_task_hear_of_its_end :: proc(t: ^testing.T) {
	begin(t)
	said: Said
	go_on := 0
	s := sl_scope_new()
	running := sl_parallel_start(s, work({data = &go_on, does = proc "contextless" (w: ^Work) {spin_until((^int)(w.data), 1)}}), -1)
	for _ in 0 ..< 3 do spawn(s, {said = &said, data = running, does = proc "contextless" (w: ^Work) {
		sl_parallel_wait((^Running)(w.data))
		say(w.said, '.')
	}})
	sl_yield() // they all wait
	intrinsics.atomic_store(&go_on, 1)
	end(s)
	core.release(running)
	testing.expect_value(t, text(&said), "...")
}

@(test)
what_a_cancelled_scope_starts_elsewhere_is_cancelled :: proc(t: ^testing.T) {
	begin(t)
	said: Said
	s := sl_scope_new()
	sl_scope_cancel(s)
	core.release(sl_parallel_start(s, work({said = &said, does = proc "contextless" (w: ^Work) {
		sl_sleep_ns(NEVER / 60)
		say(w.said, sl_unwinding == .Cancel ? 'c' : '!')
	}}), -1))
	end(s)
	testing.expect_value(t, text(&said), "c")
}

// Where a task ran is used again by the next, which a cancel that comes too late for the first isn't for.
@(test)
a_cancel_that_comes_too_late_reaches_no_other :: proc(t: ^testing.T) {
	begin(t)
	said: Said
	started := 0
	c := channel_of_bytes(1)
	defer core.release(c)
	c.flags += {.Shared}
	first, second := sl_scope_new(), sl_scope_new()
	start :: proc(s: ^Scope, started: ^int, given: Work) {
		given := given
		given.data = started
		before := intrinsics.atomic_load(started)
		core.release(sl_parallel_start(s, work(given), 1))
		spin_until(started, before + 1) // without giving way, so this doesn't hear that one has ended
	}
	start(first, &started, {does = proc "contextless" (w: ^Work) {intrinsics.atomic_add((^int)(w.data), 1)}})
	start(second, &started, {said = &said, channel = c, does = proc "contextless" (w: ^Work) {
		intrinsics.atomic_add((^int)(w.data), 1)
		item: u8
		sl_chan_recv(w.channel, &item)
		say(w.said, sl_unwinding == .None ? '.' : '!')
	}})
	sl_scope_cancel(first)
	sl_chan_close(c)
	end(first)
	end(second)
	testing.expect_value(t, text(&said), ".")
}

when !core.THREAD_SANITIZER { // which can't have a process that was forked from several threads start any
	// Whoever is on the other end may be waiting for it. This is in a process of its own, as it has to have that as its output.
	@(test)
	what_is_printed_on_a_core_comes_out_before_it_waits :: proc(t: ^testing.T) {
		begin(t)
		ends: [2]libc.FD
		if !testing.expect_value(t, libc.pipe(&ends), libc.result.OK) do return
		defer for end in ends do libc.close(end)
		status := in_a_child(&ends, proc "contextless" (data: rawptr) -> i32 {
			ends := (^[2]libc.FD)(data)
			libc.dup2(ends[1], libc.STDOUT_FILENO)
			core.release(sl_parallel_start(sl_scope_new(), work({does = proc "contextless" (w: ^Work) {
				core.sl_stdout_write(core.sl_string_copy(raw_data(string("here")), 4))
				sl_sleep_ns(NEVER)
			}}), -1))
			got: [4]u8
			return libc.read(ends[0], &got[0], len(got)) == 4 ? 0 : 1
		})
		testing.expect_value(t, status, 0)
	}

	@(private = "file")
	use_both :: proc "contextless" () {
		sl_blocking(nothing, nil)
		s := sl_scope_new()
		core.release(sl_parallel_start(s, work({does = proc "contextless" (w: ^Work) {}}), -1))
		end(s)
	}

	// Runs `does` in a process of its own, and gives what that ends with.
	@(private = "file")
	in_a_child :: proc "contextless" (data: rawptr, does: proc "contextless" (data: rawptr) -> i32) -> (status: i32) {
		child := libc.fork()
		if child == 0 {
			posix.alarm(20) // as it may be waiting for what doesn't come
			sl_tasks_after_fork()
			libc._exit(does(data))
		}
		libc.waitpid(child, &status, {})
		return
	}

	// It has only the thread that forked. What it does on the pool and on another core starts their threads again, with a watchdog of its own, and what its
	// parent was waiting on is closed.
	@(test)
	a_forked_child_starts_afresh :: proc(t: ^testing.T) {
		begin(t)
		sync.guard(&on_the_pool)
		ends: [2]libc.FD
		if !testing.expect_value(t, libc.pipe(&ends), libc.result.OK) do return
		defer for end in ends do libc.close(end)
		sl_fd_register(i32(ends[0]))
		defer sl_fd_forget(i32(ends[0]))
		use_both()
		status := in_a_child(&ends, proc "contextless" (data: rawptr) -> i32 {
			closed := libc.fcntl((^libc.FD)(data)^, .GETFD) == -1
			use_both()
			return !closed ? 1 : watch.count != 1 ? 2 : 0
		})
		testing.expect_value(t, status, 0)
	}
}

// One that's ignored, as in a program that a shell started in the background, or that has a handler stays as it is.
@(test)
signals_are_left_to_whoever_has_them :: proc(t: ^testing.T) {
	SIGNALS :: [2]libc.Signal{.SIGINT, .SIGTERM}
	before: [2]libc.sigaction_t
	for signal, i in SIGNALS do libc.sigaction(signal, nil, &before[i])
	defer for signal, i in SIGNALS do libc.sigaction(signal, &before[i], nil)
	given := [?]libc.sigaction_t{{}, {}, {}}
	given[0].sa_handler = auto_cast libc.SIG_IGN
	given[1].sa_handler = proc "c" (_: libc.Signal) {}
	given[2].sa_handler = auto_cast libc.SIG_DFL // and this one's taken
	for &action, i in given {
		for signal in SIGNALS do libc.sigaction(signal, &action, nil)
		stop_on_signals(whoever_has_them = false)
		for signal in SIGNALS {
			now: libc.sigaction_t
			libc.sigaction(signal, nil, &now)
			testing.expect_value(t, rawptr(now.sa_handler) == rawptr(action.sa_handler), i < 2)
		}
	}
}

when ODIN_OS == .Linux {
	// Writing to who has gone raises a signal that ends a program, and the system's call for this has no way to ask for none.
	@(test)
	a_file_sent_to_who_has_gone_is_only_an_error :: proc(t: ^testing.T) {
		begin(t)
		ends: [2]libc.FD
		if !testing.expect_value(t, libc.pipe(&ends), libc.result.OK) do return
		libc.close(ends[0])
		defer libc.close(ends[1])
		file := posix.open("/proc/self/exe", {}) // which has more than it's asked for
		defer posix.close(file)
		at: i64
		testing.expect_value(t, sl_send_file(i32(ends[1]), i32(file), &at, 100), -1)
		testing.expect_value(t, libc.errno(), libc.Errno.EPIPE)
		testing.expect_value(t, at, 0)
	}
}

@(test)
a_tasks_stack_is_used_again :: proc(t: ^testing.T) {
	begin(t)
	before := scheduler.free_stack_count // another test may have had this thread
	s := sl_scope_new()
	for _ in 0 ..< 200 {
		spawn(s, {does = proc "contextless" (w: ^Work) {}})
		sl_yield()
	}
	end(s)
	testing.expect_value(t, scheduler.free_stack_count, max(before, 1))
}
