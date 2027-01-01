#+build linux, darwin
package suite

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

import "../abi"
import "../core"
import "../libc"
import "../tasks"

// A program of tests, as the compiler would have written it, and what it's started with.
@(private)
Program :: struct {
	tests:       []abi.Test,
	hosts:       []abi.Test_Host,
	functions:   []abi.Test_Function,
	flags:       abi.Test_Program_Flags,
	no_tasks:    bool,
	counters:    ^abi.Test_Counters,
	begins:      proc "c" (), // what it does before the first test
	arguments:   []cstring,
	environment: [][2]cstring,
	input, said: libc.FD, // a host's standard input, and what it writes what it provides to
}

// It runs in a process of its own, as the runner keeps what it's doing for as long as the program lives.
@(private)
Running :: struct {
	child:    libc.pid_t,
	out, err: ^os.File,
}

@(private = "file")
is_program: bool // rather than the process that runs these tests
when core.ADDRESS_SANITIZER {
	// A program's process starts as a copy of that one. What its other threads hold isn't reached by any thread there, which LeakSanitizer would say of it.
	@(export)
	__lsan_is_turned_off :: proc "c" () -> i32 {return i32(is_program)}
}

@(private)
start :: proc(given: Program) -> (running: Running) {
	argv := make([dynamic]cstring, context.temp_allocator)
	append(&argv, "/proc/self/exe" when ODIN_OS == .Linux else "/bin/sh")
	append(&argv, ..given.arguments)
	for file in ([]^^os.File{&running.out, &running.err}) {
		// No test may have one of C's streams open in this process. With musl, a program's `exit` would wait for ever for one that another thread was using
		// as the program's process was made.
		file^, _ = os.create_temp_file("", "program")
		_ = os.remove(os.name(file^))
	}
	running.child = libc.fork()
	if running.child != 0 do return

	// From here on nothing may use the context, as another thread of the parent's may have had its allocator.
	is_program = true
	posix.alarm(30)
	libc.dup2(libc.FD(os.fd(running.out)), 1)
	libc.dup2(libc.FD(os.fd(running.err)), 2)
	if given.said != 0 {
		libc.dup2(given.input, 0)
		libc.dup2(given.said, 3)
	}
	for fd in libc.FD(given.said != 0 ? 4 : 3) ..< 100 do libc.close(fd) // the other ends of its pipes too, and those of other tests
	for name in ([?]cstring{"CI", "SLOPPY_SNAPSHOT_UPDATE", "SLOPPY_TEST_NO_SKIPS", "SLOPPY_TEST_BROKER"}) do posix.unsetenv(name)
	for variable in given.environment do libc.setenv(variable[0], variable[1], true)
	whole := abi.Test_Program {
		tests = {{value = raw_data(given.tests)}, i64(len(given.tests))},
		hosts = {{value = raw_data(given.hosts)}, i64(len(given.hosts))},
		functions = {{value = raw_data(given.functions)}, i64(len(given.functions))},
		flags = given.flags,
		begin = {value = given.begins != nil ? given.begins : proc "c" () {}},
		end = {value = proc "c" () {libc.fputs("the program's end\n", libc.stderr)}},
		counters = {value = given.counters},
	}
	tasks.sl_tasks_use()
	if !given.no_tasks do whole.tasks.value = &sl_test_tasks
	libc.exit(sl_test_main(i32(len(argv)), raw_data(argv[:]), &whole))
}

@(private)
Ran :: struct {
	code:     int, // or below 0 the signal that ended it
	out, err: string,
}

@(private)
end :: proc(running: Running) -> (ran: Ran) {
	status: i32
	libc.waitpid(running.child, &status, {})
	ran.code = libc.WIFEXITED(status) ? int(libc.WEXITSTATUS(status)) : -int(libc.WTERMSIG(status))
	for file, i in ([2]^os.File{running.out, running.err}) {
		text := make([]u8, 1 << 16, context.temp_allocator)
		length, _ := os.read_at(file, text, 0)
		(i == 0 ? &ran.out : &ran.err)^ = string(text[:max(length, 0)])
		os.close(file)
	}
	return
}

@(private)
run_program :: proc(given: Program) -> Ran {
	return end(start(given))
}

@(private)
Body :: proc "c" () -> u64

@(private)
a_test :: proc "contextless" (
	name: cstring, body: Body, timeout_ms: i64 = 0, tags: cstring = "", file: cstring = "a.slop", skipped: cstring = nil,
) -> (made: abi.Test) {
	made = {timeout_ms = timeout_ms, line = 7}
	made.name.value, made.body.value, made.tags.value, made.file.value, made.skipped.value = name, body, tags, file, skipped
	made.source.value, made.path.value, made.timeout.value = "/nowhere/a.slop", "tests/a.slop", "50ms"
	return
}

@(private)
text :: proc "contextless" (s: string) -> ^abi.String {
	return core.sl_string_copy(raw_data(s), i64(len(s)))
}

passes :: proc "c" () -> u64 {return 0}
panics :: proc "c" () -> u64 {
	libc.printf("about to panic\n")
	tasks.sl_panic_soft("tests/a.slop:9", "went wrong")
	return 0
}
asserts :: proc "c" () -> u64 {
	sl_test_failed = true // as one in a `for` does, whose loop goes on
	return 0
}
skips :: proc "c" () -> u64 {
	why := text("not\there")
	sl_test_skip(why)
	core.release(why)
	tasks.sl_panic_quiet("", "a skip ends the test as a failure does")
	return 0
}
dies :: proc "c" () -> u64 {
	libc.raise(.SIGKILL)
	return 0
}
leaves_an_object :: proc "c" () -> u64 {
	text("nobody releases this")
	return 0
}
keeps_an_object_until_the_end :: proc "c" () -> u64 {
	@(static)
	kept: ^abi.String
	kept = text("C releases this at the end")
	core.sl_at_end(proc "c" () {core.release(kept)})
	return 0
}

skips_for_no_reason :: proc "c" () -> u64 {
	sl_test_skip(&abi.String{})
	return 0
}

@(test)
each_test_is_said_with_how_it_went :: proc(t: ^testing.T) {
	passes_its_steps :: proc "c" () -> u64 {
		sl_test_step(text("a.feature:3: Given this"))
		sl_test_step(text("a.feature:4: When that"))
		return 0
	}
	fails_at_a_step :: proc "c" () -> u64 {
		passes_its_steps()
		return asserts()
	}
	tests := []abi.Test {
		a_test("passes", passes), a_test("panics", panics), a_test("asserts", asserts), a_test("passes after that", passes), a_test("skips", skips),
		a_test("skips for no reason", skips_for_no_reason), a_test("is a scenario", panics, skipped = "tagged @skip"), a_test("fails at a step", fails_at_a_step),
		a_test("passes its steps", passes_its_steps), a_test("asserts without a step", asserts),
	}
	ran := run_program({tests = tests})
	testing.expect_value(t, ran.code, 1)
	testing.expect_value(t, ran.out, strings.concatenate({
		"ok      passes\nabout to panic\nFAILED  panics\nFAILED  asserts\nok      passes after that\nSKIP    skips: not\there\nSKIP    skips for no reason: \n",
		"SKIP    is a scenario: tagged @skip\nFAILED  fails at a step\nok      passes its steps\nFAILED  asserts without a step\n3 passed, 4 failed\n",
	}, context.temp_allocator))
	testing.expect_value(t, ran.err, "tests/a.slop:9: panic: went wrong\na.feature:4: When that\nthe program's end\n")

	testing.expect_value(t, run_program({tests = tests[:1]}).code, 0)
	testing.expect_value(t, run_program({tests = tests[4:5]}).code, 0)
	strict := run_program({tests = tests[4:5], environment = {{"SLOPPY_TEST_NO_SKIPS", "1"}}})
	testing.expect_value(t, strict.code, 1)
	testing.expect_value(t, strict.err, "skipped, which --no-skips makes a failure: not\there\nthe program's end\n")
	// A program that measures can be without tasks.
	alone := run_program({tests = {tests[2], tests[0]}, no_tasks = true})
	testing.expect_value(t, alone.out, "FAILED  asserts\nok      passes\n1 passed, 1 failed\n")
}

@(test)
what_is_still_alive_fails_the_run :: proc(t: ^testing.T) {
	leaves := []abi.Test{a_test("leaves an object", leaves_an_object)}
	testing.expect_value(t, run_program({tests = leaves}).code, 0)
	ran := run_program({tests = leaves, environment = {{"SLOPPY_CHECK_LEAKS", "1"}}})
	testing.expect_value(t, ran.code, 99)
	testing.expect_value(t, ran.out, "ok      leaves an object\n1 passed, 0 failed\n")
	testing.expect(t, strings.contains(ran.err, "1 object"), ran.err)
	// C's functions for the end are called before that. A test that's repeated runs in a process of its own each time, which has its own end.
	keeps := []abi.Test{a_test("keeps an object", keeps_an_object_until_the_end)}
	for arguments in ([][]cstring{{}, {"--repeat", "2"}}) {
		kept := run_program({tests = keeps, arguments = arguments, environment = {{"SLOPPY_CHECK_LEAKS", "1"}}})
		testing.expect(t, kept.code == 0, kept.err)
	}
}

@(test)
counters_go_around_a_test :: proc(t: ^testing.T) {
	@(static)
	ours := abi.Test_Counters {
		begin = proc "c" () {libc.printf("counting\n")},
		end   = proc "c" () {libc.printf("counted\n")},
		say   = proc "c" () {libc.printf("        1 cycle\n")},
	}
	ran := run_program({tests = {a_test("skips", skips), a_test("passes", passes)}, counters = &ours})
	testing.expect_value(t, ran.out, `counting
counted
SKIP    skips: not	here
        1 cycle
counting
counted
ok      passes
        1 cycle
1 passed, 0 failed
`)
}

@(test)
arguments_choose_the_tests :: proc(t: ^testing.T) {
	tests := []abi.Test {
		a_test("one", passes), a_test("one and two", passes, tags = " slow web "), a_test("two", passes, file = "b.slop", tags = " slow "),
		a_test("three", passes, file = "c.slop"),
	}
	for example in ([]struct {arguments: []cstring, runs: string}{
		{{}, "one, one and two, two, three"},
		{{"--only", "one"}, "one, one and two"},
		{{"--only", "one", "--only", "two"}, "one and two"},
		{{"--file", "a.slop"}, "one, one and two"},
		{{"--file", "b.slop", "--file", "c.slop"}, "two, three"},
		{{"--tag", "slow"}, "one and two, two"},
		{{"--tag", "web", "--tag", "none"}, "one and two"},
		{{"--tag", "slo"}, ""},
		{{"--tag", ""}, ""},
		{{"--tag", "slow", "--except-tag", "web"}, "two"},
		{{"--file", "a.slop", "--tag", "slow"}, "one and two"},
		{{"--shard", "0/3"}, "one, three"},
		{{"--shard", "2/3"}, "two"},
		{{"--only", "t", "--shard", "1/2"}, "two"}, // one in every two of those that are chosen
		{{"--shard", "1/0"}, "one, one and two, two, three"},
	}) {
		ran := run_program({tests = tests, arguments = example.arguments})
		names := make([dynamic]string, context.temp_allocator)
		for line in strings.split_lines_iterator(&ran.out) do if strings.has_prefix(line, "ok      ") do append(&names, line[len("ok      "):])
		testing.expectf(t, strings.join(names[:], ", ", context.temp_allocator) == example.runs, "%v runs %v, not %v", example.arguments, names, example.runs)
	}
	tests[2].flags = {.Benches} // which is all that `--bench` runs
	testing.expect_value(t, run_program({tests = tests, flags = {.Bench}}).out, "ok      two\n1 passed, 0 failed\n")
}

@(test)
one_that_ends_in_time_isnt_called_late :: proc(t: ^testing.T) {
	// The runner is held up from before the test ends until after its time is up, as it can be on a busy machine.
	holds_the_runner_up :: proc "c" () -> u64 {
		runner := posix.getppid()
		posix.kill(runner, .SIGSTOP)
		if posix.fork() == 0 {
			libc.nanosleep(&{tv_nsec = 300_000_000}, nil)
			posix.kill(runner, .SIGCONT)
			libc._exit(0)
		}
		return 0
	}
	ran := run_program({tests = {a_test("ends in time", holds_the_runner_up, 100)}})
	testing.expect_value(t, ran.out, "ok      ends in time\n1 passed, 0 failed\n")
}

@(test)
a_test_that_takes_too_long_is_stopped :: proc(t: ^testing.T) {
	waits :: proc "c" () -> u64 {
		libc.printf("waiting\n")
		tasks.sl_sleep_ns(60_000_000_000)
		return 0
	}
	cleans_up :: proc "c" () -> u64 {
		on_stop: libc.sigaction_t
		on_stop.sa_handler = proc "c" (_: posix.Signal) {
			libc.nanosleep(&{tv_nsec = 100_000_000}, nil)
			libc.write(1, raw_data(string("cleaned up\n")), len("cleaned up\n"))
			libc._exit(0)
		}
		libc.sigaction(.SIGTERM, &on_stop, nil)
		for do libc.nanosleep(&{tv_sec = 60}, nil)
	}
	will_not_stop :: proc "c" () -> u64 {
		ignore := libc.sigaction_t{sa_handler = transmute(type_of(libc.sigaction_t{}.sa_handler))(uintptr(1))} // SIG_IGN
		libc.sigaction(.SIGTERM, &ignore, nil)
		for do libc.nanosleep(&{tv_sec = 60}, nil)
	}
	ran := run_program({
		tests = {
			a_test("ends in time", passes, 10_000), a_test("waits", waits, 50), a_test("cleans up", cleans_up, 50), a_test("won't stop", will_not_stop, 50),
			a_test("panics", panics, 10_000), a_test("skips", skips, 10_000), a_test("skips for no reason", skips_for_no_reason, 10_000),
			a_test("dies", dies, 10_000), a_test("is after them", passes),
		},
		begins = proc "c" () {libc.printf("only said once\n")}, // though a child starts with what's still to be written
	})
	testing.expect_value(t, ran.code, 1)
	testing.expect_value(t, ran.out, fmt.tprintf(`only said once
ok      ends in time
waiting
FAILED  waits
cleaned up
FAILED  cleans up
FAILED  won't stop
about to panic
FAILED  panics
SKIP    skips: not	here
SKIP    skips for no reason: %s
FAILED  dies
ok      is after them
2 passed, 5 failed
`, ""))
	late := "this test took longer than its timeout of 50ms\n"
	testing.expect_value(t, ran.err, fmt.tprintf("%s%s%stests/a.slop:9: panic: went wrong\nthe program's end\n", late, late, late))
}

// Each run is a child of its own, where `runs.ran` is how many there have been.
@(test)
a_repeated_test_passes_if_each_run_does :: proc(t: ^testing.T) {
	passes_and_prints :: proc "c" () -> u64 {
		libc.printf("run %d\n", runs.ran)
		return 0
	}
	fails_after_one :: proc "c" () -> u64 {
		passes_and_prints()
		return runs.ran > 0 ? asserts() : 0
	}
	dies_in_the_third :: proc "c" () -> u64 {
		passes_and_prints()
		flush()
		return runs.ran == 2 ? dies() : 0
	}
	leaves_one_in_the_second :: proc "c" () -> u64 {
		return runs.ran == 1 ? leaves_an_object() : 0
	}
	skips_each_time :: proc "c" () -> u64 {
		skipped^ += 1
		return skips()
	}
	@(static)
	skipped: ^int
	skipped = (^int)(libc.mmap(nil, size_of(int), {.READ, .WRITE}, {.SHARED, .ANONYMOUS}))
	ran := run_program({
		tests = {
			a_test("passes", passes_and_prints), a_test("fails after one", fails_after_one), a_test("dies in the third", dies_in_the_third),
			a_test("panics", panics), a_test("skips", skips_each_time), a_test("leaves one in the second", leaves_one_in_the_second),
		},
		arguments = {"--repeat", "3"},
		environment = {{"SLOPPY_CHECK_LEAKS", "1"}},
	})
	testing.expect_value(t, ran.code, 1)
	// What's shown is what the first run printed, or the first that failed.
	testing.expect_value(t, ran.out, `run 0
ok      passes (3 runs)
run 1
FLAKY   fails after one (2 of 3 runs failed)
run 2
FLAKY   dies in the third (1 of 3 runs failed)
about to panic
FAILED  panics (3 of 3 runs failed)
SKIP    skips: not	here
FLAKY   leaves one in the second (1 of 3 runs failed)
1 passed, 1 failed, 3 flaky
`)
	testing.expect_value(t, skipped^, 1)
	testing.expect(t, strings.contains(ran.err, "this run was ended by signal 9: Killed\n"), ran.err)
	testing.expect(t, strings.contains(ran.err, "1 object"), ran.err)
}

// Without how long each took, which is the fourth part of a line that says how a test went.
@(private = "file")
without_times :: proc(t: ^testing.T, text: string, loc := #caller_location) -> string {
	lines := strings.split_lines(text, context.temp_allocator)
	for &line in lines {
		parts := strings.split(line, "\t", context.temp_allocator)
		if parts[0] != "test" do continue
		testing.expect_value(t, len(parts), 5, loc)
		ms := 0
		for digit in parts[3] do ms = ms * 10 + int(digit - '0')
		testing.expectf(t, parts[3] != "" && 0 <= ms && ms < 10_000, "`%s` isn't how long it took", parts[3], loc = loc)
		parts[3] = "ms"
		line = strings.join(parts, "\t", context.temp_allocator)
	}
	return strings.join(lines, "\n", context.temp_allocator)
}

@(test)
a_program_is_told_a_line_for_each :: proc(t: ^testing.T) {
	prints_and_fails :: proc "c" () -> u64 {
		libc.printf("a\tb\\c\r\n")
		libc.fputs("on standard error \n\n", libc.stderr)
		return asserts()
	}
	ends_the_program :: proc "c" () -> u64 {
		libc.printf("goodbye\n")
		libc.exit(3)
	}
	tests := []abi.Test {
		a_test("passes", passes_and_prints), a_test("fails\twith a tab", prints_and_fails), a_test("fails", asserts), a_test("skips", skips),
		a_test("ends its child", ends_the_program, 10_000), a_test("ends the program", ends_the_program), a_test("is never run", passes),
	}
	passes_and_prints :: proc "c" () -> u64 {
		libc.printf("nobody is told this\n")
		return 0
	}
	whole := run_program({tests = tests[:5], arguments = {"--machine", "1"}})
	testing.expect_value(t, whole.code, 1)
	testing.expect_value(t, without_times(t, whole.out), strings.concatenate({
		"test\tpass\tpasses\tms\t\n",
		"test\tfail\tfails\\twith a tab\tms\ta\\tb\\\\c\\r\\non standard error\n",
		"test\tfail\tfails\tms\t\n",
		"test\tskip\tskips\tms\tnot\\there\n",
		"test\tfail\tends its child\tms\tgoodbye\n",
		"summary\t1\t3\t1\t0\n",
	}, context.temp_allocator))
	testing.expect_value(t, whole.err, "")

	cut := run_program({tests = tests[5:], arguments = {"--machine", "1"}, environment = {{"SLOPPY_TEST_STARTS", "1"}}})
	testing.expect_value(t, cut.code, 3)
	testing.expect_value(t, without_times(t, cut.out), "start\tends the program\ttests/a.slop\t7\ntest\tfail\tends the program\tms\tgoodbye\n")

	again := run_program({tests = {a_test("is flaky", proc "c" () -> u64 {return runs.ran == 1 ? panics() : 0})}, arguments = {"--machine", "1", "--repeat", "2"}})
	testing.expect_value(t, without_times(t, again.out), strings.concatenate({
		"test\tflaky\tis flaky\tms\tfailed 1 of 2 runs\\nabout to panic\\ntests/a.slop:9: panic: went wrong\\nthe program's end\n",
		"summary\t0\t0\t1\t0\t1\n",
	}, context.temp_allocator))
}

// A folder of this test's own, which whoever asked removes.
@(private)
folder_for_test :: proc() -> string {
	made, _ := os.make_directory_temp("", "suite", context.temp_allocator)
	return made
}

@(test)
what_changes_a_snapshot :: proc(t: ^testing.T) {
	folder := folder_for_test()
	defer os.remove_all(folder)
	kept := fmt.tprintf("%s/snapshots/page/a_name__1_.txt", folder)
	read :: proc(path: string) -> string {
		got, _ := os.read_entire_file(path, context.temp_allocator)
		return string(got)
	}
	// What the test says in its snapshot is in the environment.
	says :: proc "c" () -> u64 {
		if libc.getenv("TELL") != nil do core.sl_test_reads = proc "c" (path: cstring, length: i64) {libc.printf("read %s, %lld\n", path, length)}
		if full := libc.getenv("FULL"); full != nil {
			beside: [4096]u8
			libc.snprintf(raw_data(beside[:]), len(beside), "%s.%d.new", full, i32(libc.getpid()))
			libc.symlink("/dev/full", cstring(raw_data(beside[:])))
		}
		now, name := text(string(libc.getenv("NOW"))), text("a/name (1)")
		sl_test_failed = !sl_snapshot(name, now)
		core.release(now)
		core.release(name)
		return 0
	}
	test := a_test("says", says)
	test.source.value = fmt.ctprintf("%s/page.slop", folder)
	run_it :: proc(test: abi.Test, now: cstring, more: [][2]cstring = {}) -> Ran {
		environment := make([dynamic][2]cstring, context.temp_allocator)
		append(&environment, [2]cstring{"NOW", now})
		append(&environment, ..more)
		return run_program({tests = {test}, environment = environment[:]})
	}

	in_ci := run_it(test, "one\ntwo\n", {{"CI", "true"}})
	testing.expect_value(t, in_ci.code, 1)
	testing.expect(t, strings.has_prefix(in_ci.err, "there's no snapshot `a/name (1)` yet, and none is made where `CI` is set: "), in_ci.err)
	testing.expect(t, !os.exists(kept), "a snapshot was made in CI")

	made := run_it(test, "one\ntwo\n")
	testing.expect_value(t, made.out, fmt.tprintf("new     snapshot %s\nok      says\n1 passed, 0 failed\n", kept))
	testing.expect_value(t, read(kept), "one\ntwo\n")
	testing.expect_value(t, run_it(test, "one\ntwo\n", {{"CI", "true"}}).out, "ok      says\n1 passed, 0 failed\n")
	testing.expect_value(t, run_it(test, "one\ntwo\n", {{"TELL", "1"}}).out, fmt.tprintf("read %s, %d\nok      says\n1 passed, 0 failed\n", kept, len(kept)))

	for differs in ([]struct {now: cstring, said: string}{
		{"one\n2\n", "2: the snapshot `a/name (1)` differs\n  kept: two\n  now:  2\n"},
		{"one\n", "2: the snapshot `a/name (1)` differs\n  kept: two\n  now:  (it ends here)\n"},
		{"one\ntwo", "3: the snapshot `a/name (1)` differs\n  kept: \n  now:  (it ends here)\n"},
		{"one\ntwo\n\nfour", "3: the snapshot `a/name (1)` differs\n  kept: (it ends here)\n  now:  \n"},
	}) {
		ran := run_it(test, differs.now)
		testing.expect_value(t, ran.code, 1)
		testing.expect_value(t, ran.err, fmt.tprintf("%s:%s  help: `sloppy test --update` keeps what it is now.\nthe program's end\n", kept, differs.said))
	}
	testing.expect_value(t, read(kept), "one\ntwo\n")
	updated := run_it(test, "three", {{"SLOPPY_SNAPSHOT_UPDATE", "1"}, {"CI", "true"}})
	testing.expect_value(t, updated.out, fmt.tprintf("updated snapshot %s\nok      says\n1 passed, 0 failed\n", kept))
	testing.expect_value(t, read(kept), "three")
	os.remove(kept)
	testing.expect_value(t, run_it(test, "three", {{"SLOPPY_SNAPSHOT_UPDATE", "1"}, {"CI", "true"}}).out, made.out)

	// Where the disk is full, what's there stays, and nothing is left beside it.
	when ODIN_OS == .Linux {
		full := run_it(test, "four", {{"SLOPPY_SNAPSHOT_UPDATE", "1"}, {"FULL", fmt.ctprint(kept)}})
		testing.expect_value(t, full.err, fmt.tprintf("the snapshot `a/name (1)` can't be written: %s: No space left on device\nthe program's end\n", kept))
		testing.expect_value(t, read(kept), "three")
		there, _ := os.read_all_directory_by_path(fmt.tprintf("%s/snapshots/page", folder), context.temp_allocator)
		testing.expect_value(t, len(there), 1)
	}

	// What's there and can't be read isn't written over, and one that can't be written says why.
	os.remove(kept)
	os.make_directory(kept)
	unreadable := run_it(test, "three", {{"SLOPPY_SNAPSHOT_UPDATE", "1"}})
	testing.expect_value(t, unreadable.err, fmt.tprintf("the snapshot `a/name (1)` can't be read: %s: Is a directory\nthe program's end\n", kept))
	os.remove(kept)
	beside := fmt.tprintf("%s/snapshots/page", folder)
	if posix.geteuid() != 0 { // who can write anywhere
		_ = os.chmod(beside, {.Read_User, .Execute_User})
		unwritable := run_it(test, "three")
		testing.expect_value(t, unwritable.err, fmt.tprintf("the snapshot `a/name (1)` can't be written: %s: Permission denied\nthe program's end\n", kept))
		_ = os.chmod(beside, os.Permissions_Read_Write_All + {.Execute_User})
	}
	os.remove(beside)
	_ = os.write_entire_file(beside, "a file")
	testing.expect_value(t, run_it(test, "three", {{"SLOPPY_SNAPSHOT_UPDATE", "1"}}).err,
	                     fmt.tprintf("the snapshot `a/name (1)` can't be read: %s: Not a directory\nthe program's end\n", kept))
}

@(test)
where_a_snapshot_is_kept :: proc(t: ^testing.T) {
	for example in ([]struct {source, name, path: string, folder: int}{
		{"/home/a/page.slop", "the page", "/home/a/snapshots/page/the_page.txt", 8},
		{"/home/a.b/page", "x", "/home/a.b/snapshots/page/x.txt", 10},
		{"page.feature.slop", "../é-1.2", "snapshots/page.feature/.._é-1.2.txt", 0},
	}) {
		room: [64]u8
		path, folder, fits := snapshot_path(room[:], example.source, example.name)
		testing.expect(t, fits)
		testing.expect_value(t, string(path), example.path)
		testing.expect_value(t, folder, example.folder)
	}
	// The longest that fits has its NUL in the last byte.
	room: [31]u8
	path, _, fits := snapshot_path(room[:30], "/a/b.slop", "123456789")
	testing.expect(t, fits && string(path) == "/a/snapshots/b/123456789.txt", "a path that just fits")
	_, _, fits = snapshot_path(room[:29], "/a/b.slop", "123456789")
	testing.expect(t, fits, "a path and its NUL")
	_, _, fits = snapshot_path(room[:28], "/a/b.slop", "123456789")
	testing.expect(t, !fits, "a path without room for its NUL")
}
