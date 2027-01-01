package abi

// What the compiler writes into a test program for rt/suite to run. `compiler/src` lays it out by these, so the two can't differ.

// What a test program's `main` gives `sl_test_main`.
Test_Program :: struct {
	tests:     Rows(Test), // in the order they're written
	hosts:     Rows(Test_Host),
	functions: Rows(Test_Function),
	flags:     Test_Program_Flags,
	begin:     Word(proc "c" ()), // what a program's `main` does before its own body, and after it
	end:       Word(proc "c" ()),
	tasks:     Word(^Test_Tasks), // `sl_test_tasks`, or nil in a program without tasks, which only one that measures can be
	counters:  Word(^Test_Counters), // `sl_test_counters` in one that measures, or nil
}

// Rows after one another.
Rows :: struct($Row: typeid) {
	first: Word([^]Row),
	count: i64,
}

Test_Program_Flag :: enum u64 {
	Bench, // for `sloppy test --bench`, so only the tests that call `bench` run
	Cover, // each function says when it's entered, for a watcher's choice of tests and for `--since`
}
Test_Program_Flags :: bit_set[Test_Program_Flag; u64]

Test :: struct {
	body:       Word(proc "c" () -> u64),
	name:       Word(cstring),
	file:       Word(cstring), // the base name of the file it's in, for `--file`
	tags:       Word(cstring), // a scenario's, with a space before and after each, or ""
	source:     Word(cstring), // that file's absolute path, which its snapshots are kept beside
	path:       Word(cstring), // that file as a message names it
	line:       i64,
	timeout_ms: i64, // 0 for none
	timeout:    Word(cstring), // as it's written
	skipped:    Word(cstring), // why a scenario tagged `@skip` isn't run, or nil
	flags:      Test_Flags,
}

Test_Flag :: enum u64 {
	Sim, // a `sim test`
	Benches, // it calls `bench`
}
Test_Flags :: bit_set[Test_Flag; u64]

// A fixture for one test.
Test_Fixture :: struct {
	setup: Word(proc "c" () -> u64), // its body, which gives the box of a `Result` with what it provides
	name:  Word(cstring),
}

// A fixture for the whole run, which a process of its own hosts.
Test_Host :: struct {
	key:      Word(cstring),
	setup:    Word(proc "c" () -> u64), // its body, which gives the box of a `Result<void, Error>`
	error_at: i64, // where in that box the error is
	recorded: Word(cstring), // as `Test_Function`'s, in a build for `--since`, or nil
	made_of:  Word(cstring), // under a watcher, a number for everything `setup` is made of, which its broker keeps the fixture by, or nil
}

// What a host exits with when what it provided failed while the run had it, which fails the run.
TEST_HOST_FAILED :: 3

// A function that says when it's entered, in a build for `--since` that has a host, which tells what it ran by these.
Test_Function :: struct {
	slot:     i64,
	recorded: Word(cstring), // its name and a number for what it is, with a `:` between
}

// What the runner calls in a program with tasks. Another has nothing of the scheduler, so the runner gets to these only through the program's table.
Test_Tasks :: struct {
	after_fork: proc "c" (), // in a child that a test runs in
	finish:     proc "c" (passed: bool) -> bool, // ends what a test left, and gives whether it still passed
	host:       proc "c" (key: cstring) -> i32, // runs this fixture for the whole run, and gives the exit code
}

// And in one that measures: around a test, and then what it took.
Test_Counters :: struct {
	begin, end, say: proc "c" (),
}
