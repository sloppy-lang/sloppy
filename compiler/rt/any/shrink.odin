#+build linux, darwin
package rt_any

import "core:slice"

import "../core"
import "../libc"
import "../tasks"

// Finding the simplest choices that a test still fails on, in the same place.
//
// Each list that's tried runs in a process of its own, forked from this one, which sends back how it went and what it drew. So one that crashes, deadlocks or
// never ends takes only that process, and this one, which said the seed before it started, says what it found in the time it has.

// It gives up after this many runs, or this many seconds, whichever comes first, and says so.
RUNS_MOST :: 1000
SECONDS_MOST :: 30

// When a test with a timeout has to be over, in milliseconds on the monotonic clock, or 0. rt/suite sets it in the process that it runs such a test in.
deadline_ms: i64

// What a run that's tried has drawn so far, in memory that both processes see. What one that crashed, deadlocked or never ended had drawn is known from it, so
// that another list of choices that would do the same isn't tried.
@(private)
Live :: struct {
	count: u64,
	drawn: [LIVE_MOST]u64,
}
LIVE_MOST :: 4096
@(private = "file")
NOT_STARTED :: max(u64)
@(private = "file")
LOST_MOST :: 256

@(private = "file")
Shrink :: struct {
	test:        tasks.Sim_Test,
	seed:        u64,
	best:        []u64, // the simplest choices found that still fail
	runs, steps: int,
	ends, each:  i64, // when it has to stop, and how long one run gets, in milliseconds
	out_of_time: bool,
	said:        ^libc.FILE, // what a run that's tried writes to stderr, to tell where it failed
	place:       Place, // where the first run failed
	live:        ^Live, // nil if there was no memory to share
	drawn:       []u64, // room for what a run that's tried drew
	lost:        [LOST_MOST][]u64, // what each run that crashed, deadlocked or never ended drew
	lost_count:  int,
}

// What a run that's tried sends back, and after it the choices it drew.
@(private = "file")
Tried :: struct {
	passed, gave_up: bool,
	count:           int,
	place:           Place,
}

@(private = "file")
Seen :: enum {
	Kept, // by nobody: what it writes to stderr is kept, to read where it failed
	Shown, // as it is, saying what it makes
	Values, // only what it makes, as its failure has been seen already
}

@(private = "file")
Went :: enum {
	Lost, // it crashed, deadlocked, never ended or couldn't start, which isn't the same failure
	Passed,
	Failed,
}

// `sl_sim_test`'s hook. What the run made is shrunk, and the smallest run again where it can be seen, saying what it made. The seed is said first, so whatever
// happens here, it's known.
@(private)
run_failed :: proc "contextless" (test: tasks.Sim_Test, seed, took: u64) {
	libc.fflush(libc.stdout)
	libc.fflush(libc.stderr)
	// It may be a run of a test that made nothing. And a rule `any` couldn't keep isn't the test failing.
	if choices.run != tasks.sl_sim_run() || choices.count == 0 || choices.gave_up do return
	libc.fprintf(libc.stderr, "a simulated test failed with seed %llu, and what it made is being shrunk\n", seed)
	libc.fflush(libc.stderr)

	// One run gets twenty times what the first took, and at least two seconds, so one that never ends is given up on, and one that's only slowed by a busy
	// machine isn't taken for it.
	s := Shrink{test = test, seed = seed, each = max(i64(took / 1_000_000) * 20, 2000)}
	room := core.space(u64, choices.count)
	defer core.give_back(room)
	s.best = room
	copy(s.best, choices.drawn[:choices.count])
	shared := libc.mmap(nil, size_of(Live), {.READ, .WRITE}, {.SHARED, .ANONYMOUS})
	if shared != libc.MAP_FAILED do s.live = (^Live)(shared)
	defer if s.live != nil do libc.munmap(s.live, size_of(Live))
	now := now_ms()
	s.ends = shrink_ends(now, s.each)
	s.said = libc.tmpfile()
	if s.said == nil || s.ends - now < 2 * s.each {
		libc.fprintf(libc.stderr, "there isn't time left, within the test's timeout or the whole run's, to shrink what it made\n")
	} else {
		shrink_and_say(&s)
	}
	if s.said != nil do libc.fclose(s.said)
	core.give_back(s.drawn)
	for lost in s.lost[:s.lost_count] do core.give_back(lost)
	libc.fflush(libc.stderr)
}

// When shrinking has to stop: after SECONDS_MOST, and before the test's own timeout, and the whole run's, which `sloppy test` says in SLOPPY_TEST_DEADLINE as
// milliseconds since 1970. Each leaves room for the run that's reported.
@(private = "file")
shrink_ends :: proc "contextless" (now, each: i64) -> i64 {
	ends := now + SECONDS_MOST * 1000
	if deadline_ms > 0 do ends = min(ends, deadline_ms - each - 200)
	if whole := libc.getenv("SLOPPY_TEST_DEADLINE"); whole != nil {
		left := i64(libc.strtoll(whole, nil, 10)) - now_ms(.REALTIME)
		ends = min(ends, now + left - each - 1000)
	}
	return ends
}

@(private = "file")
now_ms :: proc "contextless" (which := libc.Clock.MONOTONIC) -> i64 {
	now: libc.timespec = ---
	libc.clock_gettime(which, &now)
	return i64(now.tv_sec) * 1000 + i64(now.tv_nsec) / 1_000_000
}

@(private = "file")
shrink_and_say :: proc "contextless" (s: ^Shrink) {
	at_first := len(s.best)
	// Once more where nobody sees it, to learn where it failed, which it does again on the same choices.
	again, first := run_apart(s, s.best, .Kept)
	s.place = first.place
	runs, steps := i32(s.runs), i32(s.steps)
	if again != .Failed {
		libc.fprintf(
			libc.stderr, "the same choices didn't fail the same way when run again, so the test depends on more than its seed, and nothing was shrunk\n",
		)
		return
	}
	if s.place.length == 0 {
		libc.fprintf(
			libc.stderr,
			"it didn't fail at an `assert`, a panic or a `try` that says where, so there's no place to keep it failing at, and nothing was shrunk; what it made:\n",
		)
	} else {
		shrink(s)
		runs, steps = i32(s.runs), i32(s.steps)
		switch {
		case s.steps == 0:
			libc.fprintf(libc.stderr, "nothing smaller fails in the same place, of %d run%s tried; what it made:\n", runs, s_for(runs))
		case s.out_of_time:
			libc.fprintf(
				libc.stderr,
				"shrunk in %d step%s, from %zu choices to %zu, in %d run%s before its time ran out, so another run may stop elsewhere; " +
				"the smallest that still fails:\n",
				steps, s_for(steps), at_first, len(s.best), runs, s_for(runs),
			)
		case:
			libc.fprintf(
				libc.stderr, "shrunk in %d step%s, from %zu choices to %zu, in %d run%s of at most %d in %d seconds; the smallest that still fails:\n",
				steps, s_for(steps), at_first, len(s.best), runs, s_for(runs), i32(RUNS_MOST), i32(SECONDS_MOST),
			)
		}
	}
	libc.fflush(libc.stderr)
	// Again, as the one that's kept, saying each value as it's made. If it's the first run's, what it says has been seen, so only the values are.
	s.ends = now_ms() + s.each
	run_apart(s, s.best, s.steps > 0 ? .Shown : .Values)
}

@(private = "file")
s_for :: proc "contextless" (count: i32) -> cstring {
	return count == 1 ? "" : "s"
}

@(private = "file")
shrink :: proc "contextless" (s: ^Shrink) {
	room := core.space(u64, len(s.best))
	defer core.give_back(room)
	for better := true; better && !spent(s); {
		better = false
		// Leave out a run of choices, as one item of a list, from the end back, longer runs first. An item of a list of `u8`s is three: whether the list goes
		// on, and the number's two.
		for length := 8; length >= 1; length -= 1 {
			for at := len(s.best) - length; at >= 0 && !spent(s); at -= 1 {
				if at + length > len(s.best) do continue
				copy(room, s.best[:at])
				copy(room[at:], s.best[at + length:])
				if try(s, room[:len(s.best) - length]) do better = true
			}
		}
		// Make a run of them 0, the simplest, which can end a list where it is.
		for length := 8; length >= 1; length /= 2 {
			for at := 0; at + length <= len(s.best) && !spent(s); at += 1 {
				if all_zero(s.best[at:][:length]) do continue
				candidate := room[:copy(room, s.best)]
				for &choice in candidate[at:][:length] do choice = 0
				if try(s, candidate) do better = true
			}
		}
		// Lower each one as far as it'll go, halving the distance each time.
		for at := 0; at < len(s.best) && !spent(s); at += 1 {
			low, high := u64(0), s.best[at]
			for low + 1 < high && at < len(s.best) && !spent(s) {
				middle := low + (high - low) / 2
				candidate := room[:copy(room, s.best)]
				candidate[at] = middle
				if try(s, candidate) {
					better = true
					high = at < len(s.best) ? s.best[at] : 0
				} else {
					low = middle
				}
			}
		}
	}
}

@(private = "file")
spent :: proc "contextless" (s: ^Shrink) -> bool {
	if s.runs >= RUNS_MOST do return true
	if now_ms() + s.each > s.ends do s.out_of_time = true
	return s.out_of_time
}

@(private = "file")
all_zero :: proc "contextless" (list: []u64) -> bool {
	for choice in list do if choice != 0 do return false
	return true
}

// Shorter, or as long and smaller at the first place they differ.
@(private)
simpler :: proc "contextless" (a, b: []u64) -> bool {
	if len(a) != len(b) do return len(a) < len(b)
	for choice, i in a do if choice != b[i] do return choice < b[i]
	return false
}

// Whether `candidate` starts as one that was lost did, as far as that one drew, where every choice past its end is 0. Then it's that run again.
@(private = "file")
lost_before :: proc "contextless" (s: ^Shrink, candidate: []u64) -> bool {
	next: for lost in s.lost[:s.lost_count] {
		for choice, i in lost do if choice != (i < len(candidate) ? candidate[i] : 0) do continue next
		return true
	}
	return false
}

// Runs the test on `candidate`, and keeps what it drew as the best if it still fails, in the same place, and is simpler.
@(private = "file")
try :: proc "contextless" (s: ^Shrink, candidate: []u64) -> (kept: bool) {
	if spent(s) || !simpler(candidate, s.best) || lost_before(s, candidate) do return false
	s.runs += 1
	went, tried := run_apart(s, candidate, .Kept)
	// One that was lost isn't the same failure, and nor is another that would draw what it drew, so that's kept.
	if went == .Lost && s.live != nil && s.live.count < LIVE_MOST && s.lost_count < LOST_MOST {
		lost := core.space(u64, int(s.live.count))
		copy(lost, s.live.drawn[:])
		s.lost[s.lost_count] = lost
		s.lost_count += 1
	}
	if went != .Failed || tried.gave_up || said(&tried.place) != said(&s.place) do return false
	// What it drew can be shorter than what it was given, when a list ended sooner. That's the one to keep.
	drew := s.drawn[:tried.count]
	if !simpler(drew, s.best) do return false
	s.best = s.best[:copy(s.best, drew)]
	s.steps += 1
	return true
}

// Runs the test on `given` in a process of its own. What it drew is in `s.drawn`.
@(private = "file")
run_apart :: proc "contextless" (s: ^Shrink, given: []u64, seen: Seen) -> (went: Went, tried: Tried) {
	if seen == .Kept {
		said := libc.fileno(s.said)
		if libc.ftruncate(said, 0) != .OK || libc.lseek(said, 0, .SET) != 0 do return
	}
	ends: [2]libc.FD
	if libc.pipe(&ends) != .OK do return
	libc.fflush(libc.stdout)
	libc.fflush(libc.stderr)
	if s.live != nil do s.live.count = NOT_STARTED // so one that never did isn't taken for one that went wrong at once
	child := libc.fork()
	if child == 0 {
		libc.close(ends[0])
		run_given(s, given, seen, ends[1])
	}
	libc.close(ends[1])
	if child < 0 {
		libc.close(ends[0])
		return
	}
	until := min(now_ms() + s.each, s.ends)
	if read_all(ends[0], slice.bytes_from_ptr(&tried, size_of(tried)), until) && tried.count <= DRAWS_MOST {
		if len(s.drawn) < tried.count do room_for(&s.drawn, tried.count)
		if read_all(ends[0], slice.to_bytes(s.drawn[:tried.count]), until) do went = tried.passed ? .Passed : .Failed
	}
	libc.close(ends[0])
	if went == .Lost do libc.kill(child, .SIGKILL)
	status: i32
	for libc.waitpid(child, &status, {}) < 0 && libc.errno() == .EINTR {}
	if !libc.WIFEXITED(status) || libc.WEXITSTATUS(status) != 0 do went = .Lost
	return
}

// The process a run that's tried has to itself, where only this thread is.
@(private = "file")
run_given :: proc "contextless" (s: ^Shrink, given: []u64, seen: Seen, to: libc.FD) -> ! {
	tasks.sl_tasks_after_fork()
	if seen != .Kept do choices.tell = libc.fdopen(libc.dup(libc.STDERR_FILENO), "w")
	if seen != .Shown {
		nowhere := libc.open("/dev/null", {.WRONLY})
		if nowhere >= 0 do libc.dup2(nowhere, libc.STDOUT_FILENO)
		libc.dup2(seen == .Kept ? libc.fileno(s.said) : nowhere, libc.STDERR_FILENO)
	}
	tasks.sl_sim_failed_hook = nil
	choices.given = given
	choices.count = 0
	choices.gave_up = false
	choices.live = s.live
	if s.live != nil do s.live.count = 0
	sent: Tried
	sent.passed = tasks.sim_test_seed(s.test, s.seed)
	sent.gave_up = choices.gave_up
	sent.count = choices.count
	libc.fflush(libc.stdout)
	libc.fflush(libc.stderr)
	if choices.tell != nil do libc.fflush(choices.tell)
	if seen == .Kept do sent.place = place_in(libc.fileno(s.said))
	all := write_all(to, slice.bytes_from_ptr(&sent, size_of(sent))) && write_all(to, slice.to_bytes(choices.drawn[:choices.count]))
	libc._exit(all ? 0 : 1)
}

@(private = "file")
write_all :: proc "contextless" (to: libc.FD, bytes: []u8) -> bool {
	for rest := bytes; len(rest) > 0; {
		went := libc.write(to, raw_data(rest), len(rest))
		if went < 0 && libc.errno() == .EINTR do continue
		if went <= 0 do return false
		rest = rest[went:]
	}
	return true
}

// Fills `into` by `until`, or says it couldn't.
@(private = "file")
read_all :: proc "contextless" (from: libc.FD, into: []u8, until: i64) -> bool {
	for rest := into; len(rest) > 0; {
		left := until - now_ms()
		if left <= 0 do return false
		ready := libc.pollfd{from, {.IN}, {}}
		if libc.poll(&ready, 1, i32(min(left, 1000))) <= 0 do continue
		got := libc.read(from, raw_data(rest), len(rest))
		if got < 0 && libc.errno() == .EINTR do continue
		if got <= 0 do return false
		rest = rest[got:]
	}
	return true
}

// Where a failure is said to be, as `orders.slop:12: assertion failed`, or nothing.
@(private = "file")
Place :: struct {
	length: int,
	text:   [504]u8,
}

@(private = "file")
said :: proc "contextless" (p: ^Place) -> string {
	return string(p.text[:p.length])
}

// From what a run wrote to stderr: the first line of the form `PATH:LINE: WHAT`, as an `assert` says, a panic's `<prelude>:40: panic` or a `try`'s
// `orders.slop:9: test failed with an error`, up to that, so the same check failing on other values is the same place. The end of what it wrote is read, as a
// run can say a lot before it fails.
@(private = "file")
place_in :: proc "contextless" (from: libc.FD) -> (place: Place) {
	@(static)
	room: [1 << 18]u8 // not on the stack, which is a task's
	size := libc.lseek(from, 0, .END)
	got := libc.pread(from, raw_data(room[:]), len(room), max(size - len(room), 0))
	rest := string(room[:max(got, 0)])
	for len(rest) > 0 {
		end := index(rest, "\n")
		line := end < 0 ? rest : rest[:end]
		rest = end < 0 ? "" : rest[end + 1:]
		if found, ok := place_of(line); ok {
			place.length = copy(place.text[:], found)
			return
		}
	}
	return
}

@(private)
place_of :: proc "contextless" (line: string) -> (place: string, ok: bool) {
	colon := index(line, ": ")
	if colon <= 0 || index(line[:colon], " ") >= 0 do return
	digits := colon
	for digits > 0 && line[digits - 1] >= '0' && line[digits - 1] <= '9' do digits -= 1
	if digits == colon || digits == 0 || line[digits - 1] != ':' do return
	what := line[colon + 2:]
	if what == "" || what[0] == ' ' do return
	if end := index(what, ": "); end >= 0 do return line[:colon + 2 + end], true
	return line, true
}

@(private = "file")
index :: proc "contextless" (text, what: string) -> int {
	at := libc.memmem(raw_data(text), len(text), raw_data(what), len(what))
	return at == nil ? -1 : int(uintptr(at) - uintptr(raw_data(text)))
}
