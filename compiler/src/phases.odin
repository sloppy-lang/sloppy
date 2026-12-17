package sloppy

import "base:intrinsics"
import "core:fmt"
import "core:time"

// Where a run's time went, for `--time`. Each moment belongs to one phase, so a phase inside another isn't counted twice. Time is counted
// in processor cycles, since the phase can change hundreds of thousands of times and reading the clock is a system call here. The clock,
// read at the start and the end, gives what a cycle is worth. Each thread has its own, and what's printed is the main one's.
Phase :: enum u8 {
	Other,
	Lex,
	Parse,
	Lower,
	Declare,
	Check,
	Generate,
	Split, // cutting a debug build's C into files and working out each file's name
	C_Compiler,
	Link,
}

@(private = "file", thread_local)
phase_now: Phase
@(private = "file", thread_local)
phase_cycle: i64
@(private = "file", thread_local)
phase_cycles: [Phase]i64
@(private = "file", thread_local)
first_cycle: i64
@(private = "file", thread_local)
first_tick: time.Tick

// Returns the previous phase, for the caller to restore: `before := enter_phase(.Lex); defer enter_phase(before)`.
enter_phase :: proc(p: Phase) -> Phase {
	now := intrinsics.read_cycle_counter()
	if first_cycle == 0 {
		first_cycle, first_tick = now, time.tick_now()
	} else {
		phase_cycles[phase_now] += now - phase_cycle
	}
	phase_cycle = now
	before := phase_now
	phase_now = p
	return before
}

current_phase :: proc() -> Phase {
	return phase_now
}

print_phases :: proc() {
	enter_phase(phase_now)
	cycles := phase_cycle - first_cycle
	if cycles <= 0 do return
	per_cycle := f64(time.tick_since(first_tick)) / f64(cycles)
	for spent, p in phase_cycles {
		if spent > 0 do fmt.eprintfln("  %-10s %v", p, time.Duration(f64(spent) * per_cycle))
	}
}
