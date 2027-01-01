package counters

import "../abi"
import "../libc"
import "../suite"

// What a test program that counts gives the runner: around a test, and then what it took.
@(export, rodata)
sl_test_counters := abi.Test_Counters {
	begin = begin_test,
	end   = end_test,
	say   = say_test,
}

@(private = "file")
of_test: Counters
@(private = "file")
refusal_said: bool // once is enough for a person

@(private = "file")
begin_test :: proc "c" () {
	start(&of_test)
}

@(private = "file")
end_test :: proc "c" () {
	stop(&of_test)
}

@(private = "file")
say_test :: proc "c" () {
	out := suite.out()
	if suite.by_machine() {
		libc.fputs("counters\t", out)
		suite.say_text(out, string(suite.test_name()))
	}
	say(out, &of_test, 1, "")
}

// What was counted in this many runs, or why nothing was, and ends the line: fields for a program, and a line of its own for a person, which starts with `of`.
@(private)
say :: proc "contextless" (out: ^libc.FILE, c: ^Counters, runs: f64, of: cstring) {
	switch {
	case c.refused != nil && suite.by_machine():
		libc.fputs("\trefused=", out)
		suite.say_text(out, string(c.refused))
		libc.fputc('\n', out)
	case c.refused != nil:
		if !refusal_said do libc.fprintf(out, "        not counted: %s\n", c.refused)
		refusal_said = true
	case suite.by_machine():
		say_fields(out, figures_of(c, runs))
		libc.fputc('\n', out)
	case:
		libc.fprintf(out, "        %s", of)
		say_figures(out, figures_of(c, runs))
		libc.fputc('\n', out)
	}
	libc.fflush(out)
}

@(private)
say_figures :: proc "contextless" (out: ^libc.FILE, figures: Figures) {
	any := false
	part :: proc "contextless" (out: ^libc.FILE, any: ^bool) {
		if any^ do libc.fputs(", ", out)
		any^ = true
	}
	if n, known := figures.instructions_a_cycle.?; known {
		part(out, &any)
		say_figure(out, n)
		libc.fputs(" instructions a cycle", out)
	}
	if n, known := figures.cache_misses.?; known {
		part(out, &any)
		say_figure(out, n)
		libc.fputs(" cache misses per 1000 instructions", out)
	}
	if share, known := figures.l1_miss_share.?; known {
		part(out, &any)
		say_percent(out, share)
		libc.fputs(" of loads missed L1", out)
	}
	if n, known := figures.branch_misses.?; known {
		part(out, &any)
		say_figure(out, n)
		libc.fputs(" branch misses per 1000 instructions", out)
	}
	if share, known := figures.stalled_front_share.?; known {
		part(out, &any)
		libc.fputs("front end stalled ", out)
		say_percent(out, share)
		libc.fputs(" of cycles", out)
	}
	if n, known := figures.totals[.Instructions].?; known {
		part(out, &any)
		say_count(out, n)
		libc.fputs(" instructions", out)
	}
	too_short := figures.instructions_a_cycle == nil || figures.cache_misses == nil || figures.l1_miss_share == nil || figures.branch_misses == nil
	switch {
	case figures.never_ran:
		if any do libc.fputs("; ", out)
		libc.fputs("a group of counters never got onto the PMU, as when it hasn't that many free: the NMI watchdog holds one, and `sudo sysctl " +
		           "kernel.nmi_watchdog=0` frees it", out)
	case too_short:
		if any do libc.fputs("; ", out)
		libc.fputs("too short for every group of counters to get a turn", out)
	case figures.scaled:
		libc.fputs(" (each group counted ", out)
		say_percent(out, figures.counted)
		libc.fputs(" of the time, and scaled)", out)
	}
}

// 950, 48.1 K, 48.1 M, 2.31 G.
@(private = "file")
say_count :: proc "contextless" (out: ^libc.FILE, n: f64) {
	switch {
	case n < 1000: libc.fprintf(out, "%.0f", n)
	case n < 1e6: libc.fprintf(out, "%.1f K", n / 1e3)
	case n < 1e9: libc.fprintf(out, "%.1f M", n / 1e6)
	case: libc.fprintf(out, "%.2f G", n / 1e9)
	}
}

// Two or three figures that mean something: 1.84, 21.3, 0.021.
@(private = "file")
say_figure :: proc "contextless" (out: ^libc.FILE, n: f64) {
	switch {
	case n >= 100: libc.fprintf(out, "%.0f", n)
	case n >= 10: libc.fprintf(out, "%.1f", n)
	case n >= 0.1, n == 0: libc.fprintf(out, "%.2f", n)
	case: libc.fprintf(out, "%.3f", n)
	}
}

@(private = "file")
say_percent :: proc "contextless" (out: ^libc.FILE, share: f64) {
	percent := share * 100
	switch {
	case percent >= 10, percent == 0: libc.fprintf(out, "%.0f%%", percent)
	case percent >= 1: libc.fprintf(out, "%.1f%%", percent)
	case: libc.fprintf(out, "%.2f%%", percent)
	}
}

// `key=value`, each after a tab.
@(private)
say_fields :: proc "contextless" (out: ^libc.FILE, figures: Figures) {
	@(static, rodata)
	NAMES := [Kind]cstring {
		.Cycles           = "cycles",
		.Instructions     = "instructions",
		.Stalled_Front    = "stalled_front",
		.Cache_References = "cache_references",
		.Cache_Misses     = "cache_misses",
		.Branches         = "branches",
		.Branch_Misses    = "branch_misses",
		.L1_Loads         = "l1d_loads",
		.L1_Misses        = "l1d_load_misses",
	}
	for total, kind in figures.totals do if n, known := total.?; known do libc.fprintf(out, "\t%s=%.1f", NAMES[kind], n)
	if n, known := figures.instructions_a_cycle.?; known do libc.fprintf(out, "\tipc=%.4f", n)
	if n, known := figures.cache_misses.?; known do libc.fprintf(out, "\tcache_mpki=%.4f\tcache_miss_share=%.4f", n, figures.cache_miss_share)
	if share, known := figures.l1_miss_share.?; known do libc.fprintf(out, "\tl1d_miss_share=%.4f", share)
	if n, known := figures.branch_misses.?; known do libc.fprintf(out, "\tbranch_mpki=%.4f\tbranch_miss_share=%.4f", n, figures.branch_miss_share)
	if share, known := figures.stalled_front_share.?; known do libc.fprintf(out, "\tfront_stall_share=%.4f", share)
	libc.fprintf(out, "\tcounted=%.4f\tscaled=%d\tthreads=%d", figures.counted, i32(figures.scaled), i32(figures.threads))
	if figures.never_ran do libc.fputs("\tnever_ran=1", out)
}
