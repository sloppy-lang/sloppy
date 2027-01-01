// Runs a test program's tests and says how each went. The `main` of a test program is a few lines from the compiler, which call `sl_test_main` with a table of
// what there is to run (abi.Test_Program). Nothing else names anything here, so no other program has any of it.
//
// A test fails by panicking: a failed `assert` panics quietly, having said why. A program that measures can be without tasks. There a panic ends the whole run,
// and an `assert` sets `sl_test_failed` and returns.
//
// As WebAssembly there's no other process, socket or shared memory. Whatever runs the module is the broker for fixtures, and runs a test with a timeout in
// another instance of it. `--machine`, `--repeat` and coverage aren't there: see page_wasi.odin.
package suite

import "../abi"
import "../core"
import "../libc"

@(private)
PAGE :: ODIN_OS == .WASI

@(private)
program: ^abi.Test_Program
@(private)
test: ^abi.Test // the one that's running
@(private)
arguments: []Argument
@(private)
program_path: cstring // what the broker starts a host with

@(private)
Argument :: struct {
	name, value: cstring,
}

// How a test went. A flaky one failed in some of its runs, under `--repeat`.
@(private)
Outcome :: enum {
	Passed,
	Failed,
	Flaky,
	Skipped,
}

// Gives the program's exit code.
@(export)
sl_test_main :: proc "c" (argc: i32, argv: [^]cstring, given: ^abi.Test_Program) -> i32 {
	program = given
	arguments = ([^]Argument)(argv[1:])[:(argc - 1) / 2]
	first := string(arguments[0].name) if argc == 3 else ""
	if .Cover in program.flags do cover_start()
	program.begin.value()
	if program.hosts.count > 0 {
		program_path = libc.realpath(argv[0])
		if first == "--fixture" do return program.tasks.value.host(arguments[0].value)
	}
	when PAGE do if first == "--timed" do return run_for_another(arguments[0].value)

	shard, shards: i32 = 0, 1
	for argument in arguments {
		switch value := argument.value; string(argument.name) {
		case "--shard": if libc.sscanf(value, "%d/%d", &shard, &shards) != 2 || shards < 1 || shard < 0 do shard, shards = 0, 1
		case "--repeat": repeats = max(int(libc.atoi(value)), 1)
		case "--leave": cover_leave(value)
		}
	}
	for word in argv[:argc] do if string(word) == "--machine" do machine_start()
	cover_say("start", "", true) // what ran before the first test is part of every test

	bench := .Bench in program.flags
	counters := program.counters.value
	went: [Outcome]i32
	chosen: i32
	for &next in rows(program.tests) {
		if bench && .Benches not_in next.flags || !is_chosen(&next) || cover_left(string(next.name.value)) do continue
		chosen += 1
		if (chosen - 1) % shards != shard do continue

		test = &next
		machine_begin()
		// Counted from just before the test to just after, so what's said about it isn't.
		if counters != nil do counters.begin()
		outcome := run()
		if counters != nil do counters.end()
		say_outcome(outcome)
		if counters != nil do counters.say()
		cover_say("test", test.name.value, outcome == .Passed)
		forget(&skip_reason)
		went[outcome] += 1
	}
	say_totals(went)
	program.end.value()
	if left_alive() do return 99
	return 1 if went[.Failed] + went[.Flaky] > 0 else 0
}

@(private)
rows :: proc "contextless" (rows: abi.Rows($Row)) -> []Row {
	return rows.first.value[:rows.count]
}

// Whether the arguments choose this test, leaving aside which of the program's copies runs it.
@(private)
is_chosen :: proc "contextless" (test: ^abi.Test) -> bool {
	by_file, in_file, by_tag, tagged: bool
	for argument in arguments {
		value := argument.value
		switch string(argument.name) {
		case "--only": if libc.strstr(test.name.value, value) == nil do return false
		case "--except-tag": if has_tag(test, string(value)) do return false
		case "--file":
			by_file = true
			in_file ||= string(value) == string(test.file.value)
		case "--tag":
			by_tag = true
			tagged ||= has_tag(test, string(value))
		}
	}
	return (!by_file || in_file) && (!by_tag || tagged)
}

@(private = "file")
has_tag :: proc "contextless" (test: ^abi.Test, name: string) -> bool {
	rest := string(test.tags.value)
	for tag in next_part(&rest, ' ') do if tag == name && name != "" do return true
	return false
}

// Takes what's before the next `separator` off the front of `rest`, or all that's left.
@(private)
next_part :: proc "contextless" (rest: ^string, separator: u8) -> (part: string, more: bool) {
	if rest^ == "" do return
	part = rest^
	end := libc.memchr(raw_data(part), i32(separator), len(part))
	if end != nil do part = part[:uintptr(end) - uintptr(raw_data(part))]
	rest^ = rest[min(len(part) + 1, len(rest)):]
	return part, true
}

// With SLOPPY_CHECK_LEAKS set, objects that are still alive at the end are a failure of their own.
@(private)
left_alive :: proc "contextless" () -> bool {
	core.call_endings()
	if libc.getenv("SLOPPY_CHECK_LEAKS") == nil || core.sl_live_objects() == 0 do return false
	core.sl_report_leaks()
	return true
}

// Nanoseconds on a clock that only goes forward, which a `sim test` doesn't set.
now :: proc "contextless" () -> i64 {
	at: libc.timespec
	libc.clock_gettime(.MONOTONIC, &at)
	return i64(at.tv_sec) * 1_000_000_000 + i64(at.tv_nsec)
}
