#+build linux, darwin
// `any<T>()` in a `sim test`, which only a test program that calls it has.
//
// Every value `any` makes is built from a list of choices, each a number below a bound, where 0 is always the simplest: an empty list, a `None`, the first
// variant, a 0. A run of a seed draws them from a generator seeded with it, and keeps them. When that run fails, the test is run again on shorter and smaller
// lists of choices, and each one that still fails is kept: see shrink.odin. A value is always made again by the same code from its choices, so a rule a type
// has, or a type's own `any`, holds for a shrunk value as it did for the first. Past the end of a list that's being tried, every choice is 0.
//
// The first `any` of a run starts its choices, so nothing else has to know whether a program makes any.
package rt_any

import "../abi"
import "../core"
import "../libc"
import "../tasks"

// A run that draws more than this gets 0 for the rest, which ends every list and picks the variant nearest a leaf, so a value always ends.
DRAWS_MOST :: 200_000

// Early seeds make small values, and later ones larger, so the first failure found tends to be small.
SIZE_MOST :: 100

// The run that's going on, or the last one.
@(private)
choices: struct {
	run:     u64, // as `sl_sim_run` numbers them
	drawn:   []u64, // room for what it's drawn, in order, of which there are `count`
	count:   int,
	given:   Maybe([]u64), // what it takes its choices from instead, in a run that's tried
	state:   u64, // the random numbers': from the seed, but apart from the order of tasks, which the seed also picks
	size:    i64,
	gave_up: bool, // a rule couldn't be kept, which isn't the test failing, so nothing's shrunk
	live:    ^Live, // in a run that's tried
	tell:    ^libc.FILE, // where each value is said as it's made, in the run that's reported
}

// What the call of `any` about to be made is bound to, or how it's written, and where it is. Both are literals in the program.
@(private = "file")
called_as, called_at: ^abi.String

// A test says it right before the call.
@(export = core.SIM)
sl_any_called :: proc "c" (label, place: ^abi.String) {
	called_as, called_at = label, place
}

// Where a panic of `any`'s helpers is said: at the call of `any` that asked.
@(export = core.SIM)
sl_any_place :: proc "c" () -> cstring {
	return cstring(called_at.bytes) if called_at != nil else core.sl_where
}

// What the value being made is bound to, given once: a value made inside it, by a type's own `any`, isn't said on its own.
@(export = core.SIM)
sl_any_label :: proc "c" () -> ^abi.String {
	label := core.text_of(called_as) if called_as != nil else ""
	called_as = nil
	return core.sl_string_copy(raw_data(label), i64(len(label)))
}

// Why `any` can't make a value here, or "" in a simulated test, on the test's own thread: anywhere else nothing picks the values. It's asked before anything's
// drawn.
@(export = core.SIM)
sl_any_refused :: proc "c" () -> ^abi.String {
	why := ""
	if run := tasks.sl_sim_run(); run != 0 {
		if run != choices.run do start(run)
	} else if tasks.sim_testing {
		why = "`any` only makes values on the test's own thread, where its seed picks them, and not in work sent to another core: make the value first, and send it"
	} else {
		why = "`any` only makes values in a `sim test`, whose seed picks them: make the test that called it a `sim test`"
	}
	return core.sl_string_copy(raw_data(why), i64(len(why)))
}

@(private = "file")
start :: proc "contextless" (run: u64) {
	choices.run = run
	choices.count = 0
	choices.state = tasks.sim.seed ~ 0x5be7a1d3c0ffee00
	choices.size = i64(min(tasks.sim.seed, SIZE_MOST))
	choices.gave_up = false
	if choices.given == nil do tasks.sl_sim_failed_hook = run_failed
}

// How large the values of this run get.
@(export = core.SIM)
sl_any_size :: proc "c" () -> i64 {
	return choices.size
}

// A choice from 0 to `bound - 1`, with `bound` read as unsigned and 0 meaning all 64 bits.
@(export = core.SIM)
sl_any_draw :: proc "c" (bound: i64) -> i64 {
	return choose(bound, nil)
}

// A choice that's `value` when it's drawn fresh, as the distance to an end is, so it's kept as a number that shrinks like any other.
@(export = core.SIM)
sl_any_draw_as :: proc "c" (bound, value: i64) -> i64 {
	return choose(bound, value)
}

@(private = "file")
choose :: proc "contextless" (bound: i64, fresh: Maybe(i64)) -> i64 {
	if choices.run != tasks.sl_sim_run() || choices.count >= DRAWS_MOST do return 0
	choice: u64
	if given, trying := choices.given.?; trying {
		if choices.count < len(given) do choice = given[choices.count]
	} else if value, known := fresh.?; known {
		choice = u64(value)
	} else {
		choice = tasks.random_after(&choices.state)
	}
	if bound != 0 do choice %= u64(bound)
	if choices.count == len(choices.drawn) do room_for(&choices.drawn, max(256, 2 * len(choices.drawn)))
	choices.drawn[choices.count] = choice
	choices.count += 1
	if live := choices.live; live != nil && choices.count <= LIVE_MOST {
		live.drawn[choices.count - 1] = choice
		live.count = u64(choices.count)
	}
	return i64(choice)
}

@(private)
room_for :: proc "contextless" (list: ^[]u64, room: int) {
	at := ([^]u64)(libc.realloc(raw_data(list^), uint(room) * size_of(u64)))
	if at == nil do libc.abort()
	list^ = at[:room]
}

// A rule couldn't be kept by anything it made, which `any` panics about.
@(export = core.SIM)
sl_any_gave_up :: proc "c" () {
	choices.gave_up = true
}

// Whether this run says what it makes. Showing a value takes a while, so it's only done then.
@(export = core.SIM)
sl_any_telling :: proc "c" () -> bool {
	return choices.tell != nil
}

@(export = core.SIM)
sl_any_tell :: proc "c" (label, text: ^abi.String) {
	if choices.tell == nil do return
	libc.fprintf(choices.tell, "  %.*s = %.*s\n", i32(label.len), label.bytes, i32(text.len), text.bytes)
	libc.fflush(choices.tell)
}
