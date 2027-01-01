#+build !wasi
package tasks

import "base:intrinsics"
import "core:testing"

import "../abi"
import "../core"
import "../libc"

// What work on other cores tells a test. Much of it can come at once.
@(private = "file")
Seen :: struct {
	times:                      [3000]i32, // how often each number was given to a core
	here, elsewhere, cancelled: i32,
}

@(private = "file")
count :: proc "contextless" (n: ^i32) {
	intrinsics.atomic_add(n, 1)
}

// A closure that holds something, which the walk over what goes to another core finds, as it does in those of a program.
@(private = "file")
Work :: struct {
	using closure: abi.Closure,
	seen:          ^Seen,
	holds:         ^abi.Object,
}

@(private = "file")
types := [?]abi.Share_Type{{drop = work_drop, trace = proc "c" (o: ^abi.Object) {core.sl_share_add((^Work)(o).holds)}}}

// A program's `main` does this, before there's another thread.
@(init, private = "file")
use_types :: proc "contextless" () {
	core.sl_shares_use(raw_data(types[:]), len(types))
}

@(private = "file")
work_drop :: proc "c" (o: ^abi.Object) {
	core.release((^Work)(o).holds)
}

// It takes a hold of its own on what it `holds`.
@(private = "file")
closure :: proc "contextless" (code: rawptr, seen: ^Seen, holds: ^abi.Object) -> ^Work {
	core.retain(holds)
	w := (^Work)(core.sl_alloc(size_of(Work), work_drop))
	w.fn.value = code
	w.seen, w.holds = seen, holds
	return w
}

@(private = "file")
work :: proc "contextless" (seen: ^Seen, does: proc "c" (w: ^Work), holds: ^abi.Object = nil) -> ^Work {
	return closure(rawptr(does), seen, holds)
}

@(private = "file")
work_on_range :: proc "contextless" (seen: ^Seen, does: proc "c" (w: ^Work, from, to: i64)) -> ^Work {
	return closure(rawptr(does), seen, nil)
}

@(private = "file")
says_where :: proc "c" (w: ^Work) {
	count(sl_task_core() == 0 ? &w.seen.here : &w.seen.elsewhere)
}

@(private = "file")
expect_panic :: proc(t: ^testing.T, want: string, loc := #caller_location) {
	if !testing.expect_value(t, sl_unwinding, abi.Unwinding.Panic, loc = loc) do return
	why := sl_take_panic()
	defer core.release(why)
	testing.expect_value(t, string(why.bytes[:why.len]), want, loc = loc)
}

@(private = "file")
end :: proc "contextless" (s: ^Scope, early := false) {
	sl_scope_end(s, early)
	core.release(s)
}

@(test)
each_number_goes_to_one_core :: proc(t: ^testing.T) {
	begin(t)
	seen: Seen
	body := work_on_range(&seen, proc "c" (w: ^Work, from, to: i64) {
		for i in from ..< to do count(&w.seen.times[i])
	})
	defer core.release(body)
	for most, i in ([]i64{0, 1, 3, 10_000}) { // cores at once, with 0 for as many as there are
		sl_parallel_for(body, len(seen.times), most)
		for times in seen.times do if times != i32(i) + 1 {
			testing.expect_value(t, times, i32(i) + 1)
			break
		}
	}
	sl_parallel_for(body, 0, 0)
	testing.expect_value(t, seen.times[0], 4)
}

// The number that panics is the first, and the other core takes its own one at a time, as each takes long. So some are left by then, and nobody takes those.
@(test)
a_panic_on_another_core_comes_out_here_and_stops_the_rest :: proc(t: ^testing.T) {
	begin(t)
	seen: Seen
	body := work_on_range(&seen, proc "c" (w: ^Work, from, to: i64) {
		if from == 0 {
			count(&w.seen.here)
			sl_panic_quiet(nil, "no number 0")
			return
		}
		for intrinsics.atomic_load(&w.seen.here) == 0 do sl_sleep_ns(GRAB_LESS_ABOVE)
		sl_sleep_ns(2 * GRAB_LESS_ABOVE)
		count(&w.seen.elsewhere)
	})
	defer core.release(body)
	COUNT :: 100
	sl_parallel_for(body, COUNT, 2)
	expect_panic(t, "no number 0")
	testing.expect(t, seen.elsewhere < COUNT - 1)

	s := sl_scope_new()
	core.release(sl_parallel_start(s, work(&seen, proc "c" (w: ^Work) {sl_panic_quiet(nil, "not this either")}), -1))
	end(s)
	expect_panic(t, "not this either")
}

@(test)
a_scope_waits_for_what_it_has_on_other_cores :: proc(t: ^testing.T) {
	begin(t)
	seen: Seen
	s := sl_scope_new()
	first := sl_parallel_start(s, work(&seen, says_where), -1)
	sl_parallel_wait(first) // and one can be waited for by itself
	core.release(first)
	testing.expect_value(t, seen.elsewhere, 1)
	for _ in 0 ..< 20 do core.release(sl_parallel_start(s, work(&seen, says_where), -1))
	end(s)
	testing.expect_value(t, seen.elsewhere, 21)
	testing.expect_value(t, seen.here, 0)
}

@(test)
what_a_scope_has_on_other_cores_stops_with_it :: proc(t: ^testing.T) {
	begin(t)
	seen: Seen
	s := sl_scope_new()
	for _ in 0 ..< 20 do core.release(sl_parallel_start(s, work(&seen, proc "c" (w: ^Work) {
		sl_sleep_ns(3_600_000_000_000)
		if sl_unwinding == .Cancel do count(&w.seen.cancelled)
	}), -1))
	end(s, early = true)
	testing.expect_value(t, seen.cancelled, 20)
	testing.expect_value(t, sl_unwinding, abi.Unwinding.None)
}

@(test)
work_can_ask_for_a_core :: proc(t: ^testing.T) {
	begin(t)
	seen: Seen
	on_core_1 :: proc "c" (w: ^Work) {
		count(sl_task_core() == 1 ? &w.seen.elsewhere : &w.seen.here)
	}
	s := sl_scope_new()
	core.release(sl_parallel_start(s, work(&seen, on_core_1), 1))
	sl_spawn_on(s, work(&seen, on_core_1), 1) // which runs by now, and this starts none
	end(s)
	testing.expect_value(t, seen.elsewhere, 2)
	testing.expect_value(t, seen.here, 0)

	s = sl_scope_new()
	NONE :: 100_000
	testing.expect(t, sl_parallel_start(s, work(&seen, on_core_1), NONE) == nil)
	why: [160]u8
	libc.snprintf(raw_data(why[:]), len(why), "there's no core 100000: 0 is the program's first thread, and the others are 1 to %lld", sl_usable_cpus())
	expect_panic(t, string(cstring(raw_data(why[:]))))
	sl_spawn_on(s, work(&seen, on_core_1), NONE)
	expect_panic(
		t, "core 100000 isn't running anything of this program's, so `spawn` with `on:` can't start one. `s.parallel(task, core: 100000)` starts it",
	)
	end(s)
	testing.expect_value(t, seen.elsewhere, 2)
}

@(test)
what_is_only_safe_on_its_thread_stays_there :: proc(t: ^testing.T) {
	begin(t)
	seen: Seen
	s := sl_scope_new()
	scope, task, held := sl_scope_new(), (^Running)(core.sl_alloc(size_of(Running), running_drop)), channel_of_bytes(1)
	weak := (^abi.Object)(core.sl_weak_new(held))
	Case :: struct {
		object: ^abi.Object,
		name:   string,
	}
	for c in ([]Case{{scope, "Scope"}, {task, "Task"}, {weak, "Weak"}}) {
		inner := work(&seen, says_where, holds = c.object)
		testing.expect(t, sl_parallel_start(s, work(&seen, says_where, holds = inner), -1) == nil)
		why: [160]u8
		libc.snprintf(raw_data(why[:]), len(why), "`%s` is only safe on the thread that made it, so it can't go to another core", cstring(raw_data(c.name)))
		expect_panic(t, string(cstring(raw_data(why[:]))))
		testing.expect_value(t, inner.flags, abi.Flags{}) // none of it's marked as shared
		testing.expect_value(t, c.object.flags, abi.Flags{})
		core.release(inner)
		testing.expect_value(t, c.object.refs, 1)
		core.release(c.object)
	}
	end(s)
	core.release(held)
	testing.expect_value(t, seen.elsewhere, 0)
}

// The task waits before the channel goes anywhere, so it isn't known yet that another thread can wake it.
@(test)
a_task_can_be_woken_from_another_core :: proc(t: ^testing.T) {
	begin(t)
	seen: Seen
	s := sl_scope_new()
	c := channel_of_bytes(1)
	sl_scope_spawn(s, work(&seen, proc "c" (w: ^Work) {
		item: u8
		if sl_chan_recv((^Channel)(w.holds), &item) && item == 'x' do count(&w.seen.here)
	}, holds = c))
	sl_yield()
	testing.expect_value(t, scheduler.shared_waiters, 0)
	core.release(sl_parallel_start(s, work(&seen, proc "c" (w: ^Work) {
		item := u8('x')
		if sl_chan_send((^Channel)(w.holds), &item) do count(&w.seen.elsewhere)
	}, holds = c), -1))
	testing.expect_value(t, scheduler.shared_waiters, 1)
	end(s)
	core.release(c)
	testing.expect_value(t, seen.elsewhere, 1)
	testing.expect_value(t, seen.here, 1)
	testing.expect_value(t, scheduler.shared_waiters, 0)
}

// A core that wakes a task of another's takes it off the channel's list first, and tells its thread after letting go of the lock. Here a cancel comes between.
@(test)
a_cancel_waits_for_what_a_task_is_about_to_be_told :: proc(t: ^testing.T) {
	begin(t)
	seen: Seen
	c := channel_of_bytes(1)
	others := sl_scope_new()
	core.release(sl_parallel_start(others, work(&seen, proc "c" (w: ^Work) {
		c := (^Channel)(w.holds)
		for intrinsics.atomic_load(&w.seen.here) == 0 do sl_sleep_ns(GRAB_LESS_ABOVE)
		sl_chan_is_closed(c) // takes the lock, and gives it back
		wake_one(c, .Receiving)
		count(&w.seen.elsewhere)
		for intrinsics.atomic_load(&w.seen.here) == 1 do intrinsics.cpu_relax() // without giving way, as another task here could give a lock back
		sl_chan_is_closed(c) // and here whoever gives it back tells them
	}, holds = c), -1))

	s := sl_scope_new()
	sl_scope_spawn(s, work(&seen, proc "c" (w: ^Work) {
		item: u8
		if !sl_chan_recv((^Channel)(w.holds), &item) do count(&w.seen.cancelled)
	}, holds = c))
	sl_yield()
	count(&seen.here) // it's waiting now
	for intrinsics.atomic_load(&seen.elsewhere) == 0 do sl_sleep_ns(GRAB_LESS_ABOVE)
	sl_scope_cancel(s)
	sl_yield()
	testing.expect_value(t, seen.cancelled, 0)
	testing.expect_value(t, scheduler.shared_waiters, 1) // which keeps this thread waiting for it
	count(&seen.here)
	end(s)
	testing.expect_value(t, seen.cancelled, 1)
	testing.expect_value(t, scheduler.shared_waiters, 0)
	end(others)
	core.release(c)
}

@(test)
a_channel_closed_on_another_core_wakes_all_in_their_order :: proc(t: ^testing.T) {
	begin(t)
	seen: Seen
	s := sl_scope_new()
	c := channel_of_bytes(1)
	TASKS :: 5
	for _ in 0 ..< TASKS do sl_scope_spawn(s, work(&seen, proc "c" (w: ^Work) {
		nth := w.seen.here
		w.seen.here += 1
		item: u8
		if sl_chan_recv((^Channel)(w.holds), &item) do return
		w.seen.times[nth] = w.seen.cancelled
		w.seen.cancelled += 1
	}, holds = c))
	sl_yield()
	testing.expect_value(t, seen.here, TASKS)
	core.release(sl_parallel_start(s, work(&seen, proc "c" (w: ^Work) {sl_chan_close((^Channel)(w.holds))}, holds = c), -1))
	end(s)
	core.release(c)
	for nth in 0 ..< i32(TASKS) do testing.expect_value(t, seen.times[nth], nth)
	testing.expect_value(t, seen.cancelled, TASKS)
}

// It tells each core once, whatever that one has under it, and what started them goes on.
@(test)
a_cancel_stops_what_runs_under_it_on_every_core :: proc(t: ^testing.T) {
	begin(t)
	RUNS :: 9
	seen: Seen
	s := sl_scope_new()
	stop := sl_cancel_new(-1)
	under_it :: proc "c" (w: ^Work) {
		inner := work(w.seen, proc "c" (w: ^Work) {
			count(&w.seen.elsewhere)
			sl_sleep_ns(3_600_000_000_000)
		})
		defer core.release(inner)
		if sl_cancel_run((^Cancel)(w.holds), inner) == .Cancelled && sl_unwinding == .None do count(&w.seen.cancelled)
	}
	for i in i64(0) ..< RUNS do core.release(sl_parallel_start(s, work(&seen, under_it, holds = stop), 1 + i % min(3, sl_usable_cpus())))
	sl_scope_spawn(s, work(&seen, under_it, holds = stop)) // and one here
	for intrinsics.atomic_load(&seen.elsewhere) < RUNS + 1 do sl_sleep_ns(GRAB_LESS_ABOVE)
	sl_cancel_cancel(stop)
	end(s)
	testing.expect_value(t, seen.cancelled, RUNS + 1)
	testing.expect_value(t, sl_cancel_state(stop), abi.Cancel_State.Cancelled)
	testing.expect(t, stop.runs == nil)
	core.release(stop)
}
