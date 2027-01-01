// What the CPU's counters saw while a test or a benchmark ran, for `sloppy test --counters` and `--bench`, with no `perf` installed.
//
// A CPU hasn't a counter for every event (a Zen 4 core has six, and the NMI watchdog takes one), so the events are opened as two groups of five, and the kernel
// counts each group whole or not at all. It takes turns between them, every millisecond or so, and says for how long each was enabled and for how long it was
// really counting. A total is then its count times the one over the other, which is an estimate, and is said to be one. Each figure is two counts from one
// group, so from the same window, which taking turns can't skew: both groups have instructions, and the first has cycles and the cache, the second branches and
// L1. Two groups get half the time each, which a short test, or a child process that lives a few milliseconds, can need.
//
// Each group is opened on every thread that the process has when counting starts, and the threads and processes that those start later count too: a worker that
// the scheduler starts during a test, and the child that a test with a timeout runs in. A thread that's there already, as a worker from an earlier test is, can
// only be counted by a group of its own. At the end they're added up.
//
// Only user space is counted, which is what the kernel allows a process to count of itself by default (perf_event_paranoid 2).
package counters

@(private)
Kind :: enum {
	Cycles,
	Instructions,
	Stalled_Front,
	Cache_References,
	Cache_Misses,
	Branches,
	Branch_Misses,
	L1_Loads,
	L1_Misses,
}

// The groups, each in the order that its events are opened and read.
@(private, rodata)
GROUPS := [2][5]Kind {
	{.Cycles, .Instructions, .Cache_References, .Cache_Misses, .Stalled_Front},
	{.Instructions, .Branches, .Branch_Misses, .L1_Loads, .L1_Misses},
}

@(private)
Group :: struct {
	has:              bit_set[Kind], // those the CPU has, by the first thread it was opened on
	scaled:           [Kind]f64, // each thread's count times its `enabled` over its `running`, added up
	enabled, running: u64, // nanoseconds, of all threads
}

@(private)
Counters :: struct {
	groups:      [2]Group,
	descriptors: [][2][5]i32, // for each thread, its events', or -1 for one that the CPU hasn't got
	threads:     int, // how many have been opened
	refused:     cstring, // why nothing could be counted, or nil
}

// Adds what was read of a group on one thread: how many events it has, for how long it was enabled, for how long it was counting, and each event's count.
@(private)
add :: proc "contextless" (group: ^Group, kinds: [5]Kind, read: []u64) {
	if len(read) < 3 do return
	events, enabled, running := read[0], read[1], read[2]
	if events > len(kinds) || u64(len(read)) < 3 + events do return
	group.enabled += enabled
	group.running += running
	if running == 0 do return
	left := read[3:][:events]
	for kind in kinds {
		if kind not_in group.has || len(left) == 0 do continue
		group.scaled[kind] += f64(left[0]) * (f64(enabled) / f64(running))
		left = left[1:]
	}
}

// What a person reads. One that's nil is from a group that never ran, or has an event that the CPU hasn't got.
@(private)
Figures :: struct {
	totals:               [Kind]Maybe(f64),
	instructions_a_cycle: Maybe(f64),
	stalled_front_share:  Maybe(f64), // of cycles
	cache_misses:         Maybe(f64), // in 1000 instructions
	cache_miss_share:     f64, // of references
	branch_misses:        Maybe(f64), // in 1000 instructions
	branch_miss_share:    f64, // of branches
	l1_miss_share:        Maybe(f64), // of loads
	counted:              f64, // the least share of the time that a group was counting
	scaled:               bool, // and so the totals are estimates
	never_ran:            bool, // a group was enabled for long enough to be counted and never was, as when the CPU hasn't room for it
	threads:              int,
}

// `runs` divides the totals, as for a benchmark's, and changes none of the shares.
@(private)
figures_of :: proc "contextless" (c: ^Counters, runs: f64 = 1) -> (figures: Figures) {
	figures.threads = c.threads
	for kind in Kind {
		for &group in c.groups do if kind in group.has && group.running > 0 {
			figures.totals[kind] = group.scaled[kind] / runs
			break
		}
	}
	first, second := &c.groups[0], &c.groups[1]
	figures.instructions_a_cycle = share(first, .Instructions, .Cycles)
	figures.stalled_front_share = share(first, .Stalled_Front, .Cycles)
	if misses, known := share(first, .Cache_Misses, .Instructions).?; known {
		figures.cache_misses = misses * 1000
		figures.cache_miss_share = share(first, .Cache_Misses, .Cache_References).? or_else 0
	}
	if misses, known := share(second, .Branch_Misses, .Instructions).?; known {
		figures.branch_misses = misses * 1000
		figures.branch_miss_share = share(second, .Branch_Misses, .Branches).? or_else 0
	}
	figures.l1_miss_share = share(second, .L1_Misses, .L1_Loads)
	figures.counted = 1 if first.enabled + second.enabled > 0 else 0
	for group in c.groups do if group.enabled > 0 {
		figures.counted = min(figures.counted, f64(group.running) / f64(group.enabled))
		figures.scaled ||= group.running < group.enabled
		figures.never_ran ||= group.running == 0 && group.enabled >= 50_000_000 // fifty milliseconds is fifty turns
	}
	return
}

// How many of one there are to each of another, if the group counted both.
@(private = "file")
share :: proc "contextless" (group: ^Group, of, to: Kind) -> Maybe(f64) {
	if group.running == 0 || of not_in group.has || to not_in group.has || group.scaled[to] <= 0 do return nil
	return group.scaled[of] / group.scaled[to]
}
