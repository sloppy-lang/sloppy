package counters

import "../libc"
import "../suite"

// A `bench` of a program that `sloppy test --bench` built. The program goes around with `while more(b) { run once }`, and has `more` written out there: it
// counts `left` down, and only calls `sl_bench_turn` once that's 0, so that a run costs what it does.
@(private)
Bench :: struct {
	left:        u64, // runs before the next look at the clock. First, as the program's code has it there
	batch:       u64, // how many runs there are between two looks
	runs:        u64, // that were measured
	phase:       enum {
		New,
		Warming_Up,
		Measuring,
		Done,
	},
	began:       i64, // the batch
	phase_began: i64,
	budget:      i64, // nanoseconds to measure for
	times:       []f64, // nanoseconds a run, of each batch
	batches:     int,
	label:       string, // the program's
	counters:    Counters,
}
#assert(offset_of(Bench, left) == 0)

@(export)
sl_bench_start :: proc "c" (label: [^]u8, label_length: i64) -> ^Bench {
	b := (^Bench)(libc.calloc(1, size_of(Bench)))
	if b == nil do no_memory()
	b.label = string(label[:label_length])
	b.budget = 1_000_000_000
	if milliseconds := libc.getenv("SLOPPY_BENCH_MS"); milliseconds != nil {
		if given := libc.strtoll(milliseconds, nil, 10); given > 0 do b.budget = i64(given) * 1_000_000
	}
	return b
}

// At the end of each batch, whether there's another. Only this reads the clock, so what that costs is spread over a batch's runs. Warming up, a batch is twice
// as long as the one before it until a fifth of the time is gone, and the last of those says how many runs make a fiftieth of the time. Each batch that's
// measured after it has that many.
@(export)
sl_bench_turn :: proc "c" (b: ^Bench) -> bool {
	now := suite.now()
	switch b.phase {
	case .New:
		b.phase = .Warming_Up
		b.phase_began = now
		b.batch = 1
	case .Warming_Up:
		if now - b.phase_began < b.budget / 5 {
			b.batch *= 2
			break
		}
		each := f64(now - b.began) / f64(b.batch)
		b.batch = u64(clamp(f64(b.budget / 50) / each, 1, 1e9)) if each > 0 else 1e9
		b.phase = .Measuring
		start(&b.counters)
		now = suite.now()
		b.phase_began = now
	case .Measuring:
		if b.batches == len(b.times) {
			room := max(2 * b.batches, 64)
			more := ([^]f64)(libc.realloc(raw_data(b.times), uint(room * size_of(f64))))
			if more == nil do no_memory()
			b.times = more[:room]
		}
		b.times[b.batches] = f64(now - b.began) / f64(b.batch)
		b.batches += 1
		b.runs += b.batch
		if now - b.phase_began >= b.budget && b.batches >= 5 {
			stop(&b.counters)
			b.phase = .Done
			return false
		}
	case .Done: return false
	}
	b.began = now
	b.left = b.batch - 1
	return true
}

// Says what was measured, unless a panic cut it short.
@(export)
sl_bench_end :: proc "c" (b: ^Bench, finished: bool) {
	if finished && b.phase == .Done do say_bench(b)
	else if b.phase == .Measuring do stop(&b.counters)
	libc.free(raw_data(b.times))
	libc.free(b)
}

@(private = "file")
no_memory :: proc "contextless" () -> ! {
	libc.fputs("sloppy test: no memory to time a benchmark\n", libc.stderr)
	libc.exit(1)
}

@(private = "file")
say_bench :: proc "contextless" (b: ^Bench) {
	out := suite.out()
	spread := spread_of(b.times[:b.batches])
	if suite.by_machine() {
		libc.fputs("bench\t", out)
		suite.say_text(out, string(suite.test_name()))
		libc.fputc('\t', out)
		suite.say_text(out, b.label)
		libc.fprintf(out, "\truns=%llu\tbatches=%d\tns=%.1f\tlow_ns=%.1f\thigh_ns=%.1f\tleast_ns=%.1f", b.runs, i32(b.batches), spread.middle, spread.low,
		             spread.high, spread.least)
	} else {
		libc.fprintf(out, "bench   %s", suite.test_name())
		if b.label != "" do libc.fprintf(out, ": %.*s", i32(len(b.label)), raw_data(b.label))
		libc.fputs(": ", out)
		say_time(out, spread.middle)
		libc.fputs(" a run, the middle half ", out)
		say_time(out, spread.low)
		libc.fputs(" to ", out)
		say_time(out, spread.high)
		libc.fprintf(out, ", %llu runs\n", b.runs)
	}
	say(out, &b.counters, f64(b.runs), "a run: ")
}

@(private)
Spread :: struct {
	least, low, middle, high: f64, // the two around the middle half are the nearest of each quarter, by rank
}

// Sorts the times.
@(private)
spread_of :: proc "contextless" (times: []f64) -> Spread {
	n := len(times)
	if n == 0 do return {}
	libc.qsort(raw_data(times), uint(n), size_of(f64), proc "c" (a, b: rawptr) -> i32 {
		x, y := (^f64)(a)^, (^f64)(b)^
		return -1 if x < y else i32(x > y)
	})
	return {
		least = times[0],
		low = times[(n + 1) / 4],
		middle = times[n / 2] if n % 2 == 1 else (times[n / 2 - 1] + times[n / 2]) / 2,
		high = times[(3 * n - 1) / 4],
	}
}

// A time to three figures: 12.3 ns, 456 µs, 1.92 ms, 1.23 s.
@(private = "file")
say_time :: proc "contextless" (out: ^libc.FILE, nanoseconds: f64) {
	n, unit := nanoseconds, cstring("ns")
	switch {
	case n >= 1e9: n, unit = n / 1e9, "s"
	case n >= 1e6: n, unit = n / 1e6, "ms"
	case n >= 1e3: n, unit = n / 1e3, "µs"
	}
	libc.fprintf(out, n >= 100 ? "%.0f %s" : n >= 10 ? "%.1f %s" : "%.2f %s", n, unit)
}
