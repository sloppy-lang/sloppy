#+build linux
package counters

import "base:intrinsics"
import "core:log"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sys/linux"
import "core:sys/posix"
import "core:testing"

import "../libc"

@(test)
why_the_kernel_refused :: proc(t: ^testing.T) {
	testing.expect_value(t, string(why_not(.EACCES, 4)),
	                     "the kernel doesn't allow counting here: perf_event_paranoid is 4; `sudo sysctl kernel.perf_event_paranoid=2` allows it")
	testing.expect(t, strings.contains(string(why_not(.EPERM, 3)), "perf_event_paranoid is 3;"))
	testing.expect(t, strings.contains(string(why_not(.EACCES, 2)), "though perf_event_paranoid is 2, so something else refuses it"))
	testing.expect(t, strings.contains(string(why_not(.EPERM, nil)), "can't be read"))
	testing.expect(t, strings.contains(string(why_not(.ENOENT, 2)), "no hardware counters"))
	testing.expect(t, strings.contains(string(why_not(.ENOSYS, 2)), "no perf_event_open"))
	testing.expect(t, strings.contains(string(why_not(.EMFILE, 2)), "file descriptors"))
	testing.expect_value(t, string(why_not(.EINVAL, 2)), "perf_event_open failed: Invalid argument")
}

// What a process of its own that counted found, as counting is of a whole process, and this one has the threads of other tests.
@(private = "file")
Seen :: struct {
	refused:                                  [400]u8,
	one, calls, nine, a_run:                  Figures,
	after_one, after_nine, after_bench, left: int, // open descriptors, beside those that were open before
	batches, runs, measured:                  int,
	ended:                                    bool,
}

@(private = "file")
in_a_process :: proc(t: ^testing.T, what: proc "contextless" (seen: ^Seen), loc := #caller_location) -> Seen {
	seen := (^Seen)(libc.mmap(nil, size_of(Seen), {.READ, .WRITE}, {.SHARED, .ANONYMOUS}))
	child := libc.fork()
	if child == 0 {
		what(seen)
		seen.ended = true
		libc._exit(0)
	}
	libc.waitpid(child, nil, {})
	testing.expect(t, seen.ended, "the process for this died", loc = loc)
	return seen^
}

// Work that loads, stores, branches and misses the cache.
@(private = "file")
work :: proc "contextless" (rounds: int) {
	SIZE :: 1 << 18
	table := ([^]u32)(libc.calloc(SIZE, size_of(u32)))
	defer libc.free(table)
	sum: u32
	at: u32 = 1
	for _ in 0 ..< rounds do for i in u32(0) ..< SIZE {
		at = at * 1103515245 + 12345
		table[at % SIZE] += i
		sum += table[(at >> 7) % SIZE]
	}
	@(static)
	kept: u32
	intrinsics.volatile_store(&kept, sum)
}

@(private = "file")
open_descriptors :: proc "contextless" () -> (n: int) {
	all := libc.opendir("/proc/self/fd")
	for libc.readdir(all) != nil do n += 1
	libc.closedir(all)
	return
}

@(private = "file")
begin_counting :: proc "contextless" (c: ^Counters, seen: ^Seen) -> bool {
	start(c)
	if c.refused != nil do libc.snprintf(raw_data(seen.refused[:]), len(seen.refused), "%s", c.refused)
	return c.refused == nil
}

@(test)
counting_reaches_every_thread :: proc(t: ^testing.T) {
	seen := in_a_process(t, proc "contextless" (seen: ^Seen) {
		before := open_descriptors()
		c: Counters
		if !begin_counting(&c, seen) do return
		work(8)
		stop(&c)
		seen.one = figures_of(&c)
		seen.after_one = open_descriptors() - before

		// A call of the kernel's is a few instructions here and hundreds there.
		if !begin_counting(&c, seen) do return
		for _ in 0 ..< 20_000 do linux.getppid()
		stop(&c)
		seen.calls = figures_of(&c, 20_000)

		// Four threads that are there already, which need groups of their own, and four that are started while it counts.
		@(static)
		ready, going, over: i32
		threads: [8]libc.pthread_t
		for &thread in threads[:4] do libc.pthread_create(&thread, nil, proc "c" (_: rawptr) -> rawptr {
			intrinsics.atomic_add(&ready, 1)
			for intrinsics.atomic_load(&going) == 0 do linux.sched_yield()
			work(8)
			intrinsics.atomic_add(&over, 1)
			for intrinsics.atomic_load(&going) == 1 do linux.sched_yield() // it's there until the counting stops
			return nil
		}, nil)
		for intrinsics.atomic_load(&ready) < 4 do linux.sched_yield()
		if !begin_counting(&c, seen) do return
		intrinsics.atomic_store(&going, 1)
		for &thread in threads[4:] do libc.pthread_create(&thread, nil, proc "c" (_: rawptr) -> rawptr {
			work(8)
			return nil
		}, nil)
		work(8)
		for thread in threads[4:] do posix.pthread_join(thread, nil)
		for intrinsics.atomic_load(&over) < 4 do linux.sched_yield()
		stop(&c)
		intrinsics.atomic_store(&going, 2)
		for thread in threads[:4] do posix.pthread_join(thread, nil)
		seen.nine = figures_of(&c)
		seen.after_nine = open_descriptors() - before
	})
	if !can_count(t, &seen) do return

	for figures in ([]Figures{seen.one, seen.nine}) {
		testing.expect(t, instructions(figures) > 0 && figures.instructions_a_cycle != nil)
		testing.expect(t, figures.counted > 0 && figures.counted <= 1)
		for share in ([]f64{figures.cache_miss_share, figures.l1_miss_share.? or_else 0, figures.branch_miss_share}) {
			testing.expect(t, share >= 0 && share <= 1 + 1e-9)
		}
	}
	testing.expect_value(t, seen.one.threads, 1)
	testing.expect_value(t, seen.nine.threads, 5)
	in_a_call, in_one, in_nine := instructions(seen.calls), instructions(seen.one), instructions(seen.nine)
	testing.expectf(t, in_a_call > 0 && in_a_call < 100, "a call took %v instructions, so the kernel's are counted", in_a_call)
	// The same work on nine threads. More than six times as much shows that both kinds of thread were counted.
	testing.expectf(t, in_nine > 6 * in_one && in_nine < 12 * in_one, "nine threads took %v instructions, and one takes %v", in_nine, in_one)
	testing.expect_value(t, seen.after_one, 0)
	testing.expect_value(t, seen.after_nine, 0)
}

@(private = "file")
instructions :: proc(figures: Figures) -> f64 {
	return figures.totals[.Instructions].? or_else 0
}

// A benchmark's loop, as the compiler writes it.
@(private = "file")
more :: proc "contextless" (b: ^Bench) -> bool {
	if b.left == 0 do return sl_bench_turn(b)
	b.left -= 1
	return true
}

@(test)
a_benchmark_counts_what_it_measures :: proc(t: ^testing.T) {
	seen := in_a_process(t, proc "contextless" (seen: ^Seen) {
		before := open_descriptors()
		libc.setenv("SLOPPY_BENCH_MS", "50", true)
		c: Counters
		if !begin_counting(&c, seen) do return
		work(8)
		stop(&c)
		seen.one = figures_of(&c)

		b := sl_bench_start(nil, 0)
		for more(b) {
			if b.phase == .Measuring do seen.measured += 1
			work(1)
		}
		seen.batches, seen.runs = b.batches, int(b.runs)
		seen.a_run = figures_of(&b.counters, f64(b.runs))
		if b.counters.refused != nil do return
		b.phase = .New // so that its end says nothing, for which there has to be a test
		sl_bench_end(b, true)
		seen.after_bench = open_descriptors() - before

		// One that a panic ends while it measures.
		b = sl_bench_start(nil, 0)
		for b.phase != .Measuring do sl_bench_turn(b)
		sl_bench_turn(b)
		seen.left = open_descriptors() - before // so that what's closed after it is known to have been open
		sl_bench_end(b, false)
		seen.left = open_descriptors() - before if seen.left > 0 else -1
	})
	if !can_count(t, &seen) do return
	testing.expect(t, seen.batches >= 5 && seen.runs >= seen.batches)
	testing.expect_value(t, seen.runs, seen.measured)
	a_run, eight := instructions(seen.a_run), instructions(seen.one)
	testing.expectf(t, a_run > eight / 16 && a_run < eight, "a run of one round took %v instructions, and eight rounds take %v", a_run, eight)
	testing.expect_value(t, seen.after_bench, 0)
	testing.expect_value(t, seen.left, 0)
}

// Whether that process could count. Where the machine doesn't let it, there's nothing to check but that it says so.
@(private = "file")
can_count :: proc(t: ^testing.T, seen: ^Seen) -> bool {
	if seen.refused[0] == 0 do return true
	why := string(cstring(raw_data(seen.refused[:])))
	setting, _ := os.read_entire_file("/proc/sys/kernel/perf_event_paranoid", context.temp_allocator)
	status, _ := os.read_entire_file("/proc/self/status", context.temp_allocator)
	events, _ := filepath.glob("/sys/bus/event_source/devices/cpu*/events/instructions", context.temp_allocator)
	allowed := (strconv.parse_int(strings.trim_space(string(setting))) or_else 9) <= 2 && len(events) > 0 && strings.contains(string(status), "\nSeccomp:\t0\n")
	testing.expectf(t, !allowed, "this machine lets a process count, and it's refused: %s", why)
	log.infof("counting isn't checked: %s", why)
	return false
}

@(test)
a_refusal_is_said_and_nothing_made_up :: proc(t: ^testing.T) {
	seen := in_a_process(t, proc "contextless" (seen: ^Seen) {
		// The kernel refuses `perf_event_open`, as in a container.
		Instruction :: struct {
			code:    u16,
			yes, no: u8,
			value:   u32,
		}
		LOAD_NUMBER, EQUAL, RETURN :: 0x20, 0x15, 0x06
		refuse := [?]Instruction {
			{code = LOAD_NUMBER},
			{code = EQUAL, no = 1, value = u32(linux.SYS_perf_event_open)},
			{code = RETURN, value = 0x0005_0000 | u32(linux.Errno.EACCES)},
			{code = RETURN, value = 0x7fff_0000},
		}
		filter := struct {
			length:       u16,
			instructions: rawptr,
		}{len(refuse), &refuse}
		NO_NEW_PRIVILEGES, FILTER_CALLS :: 38, 22
		libc.prctl(NO_NEW_PRIVILEGES, uint(1), uint(0), uint(0), uint(0))
		libc.prctl(FILTER_CALLS, uint(2), &filter, uint(0), uint(0))
		c: Counters
		begin_counting(&c, seen)
		stop(&c)
		seen.one = figures_of(&c)
	})
	why := string(cstring(raw_data(seen.refused[:])))
	testing.expectf(t, strings.contains(why, "refused to count") || strings.contains(why, "allow counting"), "it says %q", why)
	testing.expect_value(t, seen.one, Figures{})
}
