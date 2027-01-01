#+build !wasi
package counters

import "core:math"
import "core:testing"

import "../libc"

// Counters as they are once every event was there for the first thread.
@(private)
all_opened :: proc() -> (c: Counters) {
	for &group, g in c.groups do for kind in GROUPS[g] do group.has += {kind}
	c.threads = 1
	return
}

// The first group counted all the time. The second counted on two threads, a quarter of the time on one and half of it on the other.
@(private = "file")
two_threads :: proc() -> Counters {
	c := all_opened()
	add(&c.groups[0], GROUPS[0], {5, 1000, 1000, 2000, 3000, 280, 80, 500})
	add(&c.groups[1], GROUPS[1], {5, 1000, 250, 750, 150, 3, 300, 30})
	add(&c.groups[1], GROUPS[1], {5, 1000, 500, 1500, 300, 6, 600, 60})
	return c
}

@(private = "file")
near :: proc(t: ^testing.T, got: Maybe(f64), wanted: f64, loc := #caller_location, said := #caller_expression(got)) {
	n, known := got.?
	testing.expectf(t, known && math.abs(n - wanted) <= 1e-9 * (math.abs(n) + math.abs(wanted) + 1), "%s is %v and not %v", said, got, wanted, loc = loc)
}

@(test)
a_count_is_scaled_by_how_long_its_group_was_counting :: proc(t: ^testing.T) {
	c := two_threads()
	near(t, c.groups[0].scaled[.Cycles], 2000)
	near(t, c.groups[0].scaled[.Instructions], 3000)
	// 750 in a quarter of the time are 3000 in all of it, and so are 1500 in half.
	near(t, c.groups[1].scaled[.Instructions], 6000)
	near(t, c.groups[1].scaled[.Branches], 150 * 4 + 300 * 2)
	near(t, c.groups[1].scaled[.L1_Misses], 30 * 4 + 60 * 2)
	testing.expect_value(t, c.groups[1].enabled, 2000)
	testing.expect_value(t, c.groups[1].running, 750)
}

@(test)
a_figure_is_two_counts_of_one_group :: proc(t: ^testing.T) {
	c := two_threads()
	f := figures_of(&c)
	near(t, f.instructions_a_cycle, 1.5)
	near(t, f.stalled_front_share, 0.25)
	near(t, f.cache_misses, 1000.0 * 80 / 3000)
	near(t, f.cache_miss_share, 80.0 / 280)
	near(t, f.l1_miss_share, 0.1)
	near(t, f.branch_misses, 4) // by the instructions that their own group counted
	near(t, f.branch_miss_share, 0.02)
	near(t, f.totals[.Cycles], 2000)
	near(t, f.totals[.Instructions], 3000)
	near(t, f.totals[.L1_Loads], 2400)
	near(t, f.totals[.Branch_Misses], 24)
	near(t, f.counted, 0.375)
	testing.expect(t, f.scaled && !f.never_ran)
}

@(test)
the_number_of_runs_divides_totals_and_no_shares :: proc(t: ^testing.T) {
	c := two_threads()
	f := figures_of(&c, 10)
	near(t, f.totals[.Cycles], 200)
	near(t, f.totals[.Branch_Misses], 2.4)
	near(t, f.instructions_a_cycle, 1.5)
	near(t, f.cache_misses, 1000.0 * 80 / 3000)
	near(t, f.l1_miss_share, 0.1)
}

@(test)
a_group_that_never_counted_has_no_figures :: proc(t: ^testing.T) {
	c := all_opened()
	add(&c.groups[0], GROUPS[0], {5, 1000, 1000, 2000, 3000, 280, 80, 500})
	add(&c.groups[1], GROUPS[1], {5, 1000, 0, 0, 0, 0, 0, 0})
	f := figures_of(&c)
	testing.expect(t, f.instructions_a_cycle != nil && f.cache_misses != nil)
	testing.expect(t, f.branch_misses == nil && f.l1_miss_share == nil && f.totals[.Branches] == nil)
	testing.expect(t, f.counted == 0 && f.scaled)
	testing.expect(t, !f.never_ran) // as a microsecond is too short to say more than that

	add(&c.groups[1], GROUPS[1], {5, 60_000_000, 0, 0, 0, 0, 0, 0})
	testing.expect(t, figures_of(&c).never_ran)
}

@(test)
an_event_that_the_cpu_has_not_got_leaves_the_others_in_their_places :: proc(t: ^testing.T) {
	c := all_opened()
	c.groups[0].has -= {.Stalled_Front}
	c.groups[1].has -= {.Branches}
	add(&c.groups[0], GROUPS[0], {4, 100, 100, 50, 60, 7, 3})
	add(&c.groups[1], GROUPS[1], {4, 100, 100, 60, 9, 40, 4})
	f := figures_of(&c)
	testing.expect_value(t, f.stalled_front_share, nil)
	near(t, f.cache_miss_share, 3.0 / 7)
	near(t, c.groups[1].scaled[.Branch_Misses], 9)
	near(t, f.branch_misses, 150)
	near(t, f.branch_miss_share, 0)
	near(t, f.l1_miss_share, 0.1)
}

@(test)
what_was_not_read_whole_is_left_out :: proc(t: ^testing.T) {
	c := all_opened()
	add(&c.groups[0], GROUPS[0], {9, 100, 100, 1, 2, 3}) // it says it has more events than there are
	add(&c.groups[0], GROUPS[0], {4, 100})
	add(&c.groups[0], GROUPS[0], {5, 1000, 1000, 2000, 3000, 280, 80})
	testing.expect_value(t, c.groups[0].enabled, 0)
	testing.expect_value(t, c.groups[0].scaled[.Cycles], 0)
}

@(test)
what_a_person_and_a_program_read :: proc(t: ^testing.T) {
	said :: proc(t: ^testing.T, say: proc "contextless" (out: ^libc.FILE, figures: Figures), c: ^Counters, wanted: string, loc := #caller_location) {
		text: [^]u8
		length: uint
		out := libc.open_memstream(&text, &length)
		say(out, figures_of(c))
		libc.fclose(out)
		defer libc.free(text)
		testing.expect_value(t, string(text[:length]), wanted, loc = loc)
	}
	c := two_threads()
	said(t, say_figures, &c, "1.50 instructions a cycle, 26.7 cache misses per 1000 instructions, 10% of loads missed L1, " +
	     "4.00 branch misses per 1000 instructions, front end stalled 25% of cycles, 3.0 K instructions (each group counted 38% of the time, and scaled)")
	said(t, say_fields, &c, "\tcycles=2000.0\tinstructions=3000.0\tstalled_front=500.0\tcache_references=280.0\tcache_misses=80.0\tbranches=1200.0" +
	     "\tbranch_misses=24.0\tl1d_loads=2400.0\tl1d_load_misses=240.0\tipc=1.5000\tcache_mpki=26.6667\tcache_miss_share=0.2857\tl1d_miss_share=0.1000" +
	     "\tbranch_mpki=4.0000\tbranch_miss_share=0.0200\tfront_stall_share=0.2500\tcounted=0.3750\tscaled=1\tthreads=1")

	nothing := all_opened()
	said(t, say_figures, &nothing, "too short for every group of counters to get a turn")
	said(t, say_fields, &nothing, "\tcounted=0.0000\tscaled=0\tthreads=1")
	add(&nothing.groups[1], GROUPS[1], {5, 60_000_000, 0, 0, 0, 0, 0, 0})
	said(t, say_figures, &nothing, "a group of counters never got onto the PMU, as when it hasn't that many free: the NMI watchdog holds one, and " +
	     "`sudo sysctl kernel.nmi_watchdog=0` frees it")
	said(t, say_fields, &nothing, "\tcounted=0.0000\tscaled=1\tthreads=1\tnever_ran=1")
}

@(test)
the_middle_of_times_and_what_is_around_it :: proc(t: ^testing.T) {
	testing.expect_value(t, spread_of({9, 1, 5, 3, 7}), Spread{least = 1, low = 3, middle = 5, high = 7})
	testing.expect_value(t, spread_of({4, 1, 3, 2}), Spread{least = 1, low = 2, middle = 2.5, high = 3})
	testing.expect_value(t, spread_of({9}), Spread{least = 9, low = 9, middle = 9, high = 9})
}
