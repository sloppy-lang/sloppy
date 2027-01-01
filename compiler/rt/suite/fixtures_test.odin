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

@(private = "file")
a_fixture :: proc "contextless" (name: cstring, setup: Body) -> (made: abi.Test_Fixture) {
	made.name.value, made.setup.value = name, setup
	return
}

// What these provide: a number in the box of a `Result`.
@(private = "file")
Box :: struct {
	using object: abi.Object,
	number:       i64,
}

@(private = "file")
boxed :: proc "contextless" (number: i64) -> ^Box {
	box := (^Box)(core.sl_alloc(size_of(Box), nil))
	box.number = number
	return box
}

@(private = "file")
provide :: proc "contextless" (number: i64) {
	box := boxed(number)
	sl_lab_fixture_provide(box)
	core.release(box)
}

// Uses it, and says what it gave.
@(private = "file")
use :: proc "contextless" (fixture: ^abi.Test_Fixture) {
	box := (^Box)(sl_lab_fixture_use(fixture))
	if box == nil do return
	libc.printf("got %lld\n", box.number)
	core.release(box)
}

// A task that does this, in the scope.
@(private = "file")
spawn :: proc "contextless" (scope: ^tasks.Scope, does: proc "c" (_: ^abi.Closure)) {
	task := (^abi.Closure)(core.sl_alloc(size_of(abi.Closure), nil))
	task.fn.value = rawptr(does)
	tasks.sl_scope_spawn(scope, task)
}

@(test)
a_fixture_waits_until_the_test_is_over :: proc(t: ^testing.T) {
	@(static)
	ours: [3]abi.Test_Fixture
	database :: proc "c" () -> u64 {
		libc.printf("database starts\n")
		provide(5)
		libc.printf("database ends\n")
		return 0
	}
	server :: proc "c" () -> u64 {
		libc.printf("server starts\n")
		use(&ours[0])
		provide(6)
		libc.printf("server ends\n")
		return 0
	}
	returns :: proc "c" () -> u64 { // as one without `provide` does
		return u64(uintptr(boxed(7)))
	}
	uses_all :: proc "c" () -> u64 {
		for &fixture in ours[1:] do use(&fixture)
		use(&ours[0]) // it's there already, and ends last, as the server uses it
		return 0
	}
	uses_and_panics :: proc "c" () -> u64 {
		use(&ours[0])
		return panics()
	}
	ours = {a_fixture("database", database), a_fixture("server", server), a_fixture("returns", returns)}
	ran := run_program({
		tests = {a_test("uses all", uses_all), a_test("uses none", passes), a_test("uses and panics", uses_and_panics)},
		environment = {{"SLOPPY_CHECK_LEAKS", "1"}},
	})
	testing.expect_value(t, ran.code, 1)
	testing.expect_value(t, ran.out, `server starts
database starts
got 5
got 6
got 7
got 5
server ends
database ends
ok      uses all
ok      uses none
database starts
got 5
about to panic
database ends
FAILED  uses and panics
2 passed, 1 failed
`)
	testing.expect_value(t, ran.err, "tests/a.slop:9: panic: went wrong\nthe program's end\n")
}

@(test)
a_fixture_that_fails :: proc(t: ^testing.T) {
	@(static)
	ours: [7]abi.Test_Fixture
	skipping :: proc "c" () -> u64 {
		why := text("no database here")
		sl_lab_fixture_skip(why)
		core.release(why)
		return u64(uintptr(boxed(0))) // the error that it returns
	}
	late :: proc "c" () -> u64 {
		provide(1)
		return panics()
	}
	// One that provides from a `scope` with a task in it, which has this long once the test is over.
	holds :: proc "contextless" (does: proc "c" (_: ^abi.Closure), ns: i64) -> u64 {
		scope := tasks.sl_scope_new()
		spawn(scope, does)
		box := boxed(2)
		sl_lab_fixture_hold(box)
		core.release(box)
		name := text("holds")
		sl_lab_fixture_scope_end(scope, 0, ns, name)
		core.release(name)
		core.release(scope)
		return u64(uintptr(sl_lab_fixture_held()))
	}
	task_panics :: proc "c" () -> u64 {
		return holds(proc "c" (_: ^abi.Closure) {panics()}, 1_000_000)
	}
	task_takes_30_ms :: proc "c" (_: ^abi.Closure) {
		held := tasks.sl_defer_begin()
		tasks.sl_sleep_ns(30_000_000)
		tasks.sl_defer_end(held)
	}
	task_is_late :: proc "c" () -> u64 {
		return holds(task_takes_30_ms, 1_000_000)
	}
	task_panics_after :: proc "c" () -> u64 {
		return holds(proc "c" (_: ^abi.Closure) {
			task_takes_30_ms(nil)
			panics()
		}, 10_000_000_000)
	}
	uses_it :: proc "c" () -> u64 {
		at := int(test.line)
		use(&ours[at])
		if ours[at].setup.value == skipping {
			sl_test_error_write(text("not said, as it's skipped"), true)
			sl_test_failed = true
		} else if tasks.sl_unwinding == .None {
			tasks.sl_sleep_ns(1_000_000)
			sl_test_error_write(text("the test"), true)
		}
		return 0
	}
	ours = {
		a_fixture("broken", panics), a_fixture("skipping", skipping), a_fixture("late", late), a_fixture("task panics", task_panics),
		a_fixture("task is late", task_is_late), a_fixture("task panics after", task_panics_after), a_fixture("gives nothing", passes),
	}
	tests: [7]abi.Test
	for &test, i in tests {
		test = a_test(ours[i].name.value, uses_it)
		test.line = i64(i)
	}
	ran := run_program({tests = tests[:]})
	testing.expect_value(t, ran.code, 1)
	testing.expect_value(t, ran.out, `about to panic
FAILED  broken
got 0
SKIP    skipping: no database here
got 1
about to panic
ok      late
about to panic
got 2
FAILED  task panics
got 2
FAILED  task is late
got 2
about to panic
FAILED  task panics after
FAILED  gives nothing
1 passed, 5 failed
`)
	testing.expect_value(t, ran.err, `tests/a.slop:9: panic: went wrong
broken: panic: went wrong
the test
tests/a.slop:9: panic: went wrong
the fixture late panicked while ending, which doesn't change how the test went: went wrong
tests/a.slop:9: panic: went wrong
the test
a task of the fixture task panics panicked, so the test failed: went wrong
the test
the fixture holds's scope was still waiting for 1 task 0.001 s after its tests, so it was cancelled
the test
tests/a.slop:9: panic: went wrong
a task of the fixture task panics after panicked, so the test failed: went wrong
gives nothing: panic: this fixture ended without providing anything
the program's end
`)
}

@(private = "file")
pipe :: proc() -> (from, to: libc.FD) {
	ends: [2]libc.FD
	libc.pipe(&ends)
	for end in ends do libc.fcntl(end, .SETFD, posix.FD_CLOEXEC)
	return ends[0], ends[1]
}

// The line that's said there.
@(private = "file")
line_from :: proc(from: libc.FD) -> string {
	room := make([]u8, 4096, context.temp_allocator)
	length := 0
	for length < len(room) && (length == 0 || room[length - 1] != '\n') {
		got := libc.read(from, raw_data(room[length:]), 1)
		if got <= 0 do break
		length += got
	}
	return string(room[:length])
}

@(test)
a_host_provides_until_the_run_is_over :: proc(t: ^testing.T) {
	gives :: proc "contextless" () {
		said := text("{\"port\":\t1}\n")
		sl_lab_host_give(said)
		core.release(said)
	}
	provides :: proc "c" () -> u64 {
		sl_cover_enter(2)
		gives()
		libc.printf("the run is over\n")
		return 0
	}
	panics_late :: proc "c" () -> u64 {
		gives()
		return panics()
	}
	its_task_panics :: proc "c" () -> u64 {
		scope := tasks.sl_scope_new()
		spawn(scope, proc "c" (_: ^abi.Closure) {panics()})
		gives()
		name := text("host")
		sl_lab_fixture_scope_end(scope, 0, 1_000_000, name)
		core.release(name)
		core.release(scope)
		return 0
	}
	skips_it :: proc "c" () -> u64 {
		why := text("no docker")
		sl_lab_host_skip(why)
		core.release(why)
		return 0
	}
	Failed :: struct {
		using object: abi.Object,
		is_error:     bool,
		error:        abi.Word(^abi.String),
	}
	fails :: proc "c" () -> u64 {
		failed := (^Failed)(core.sl_alloc(size_of(Failed), proc "c" (failed: ^abi.Object) {core.release((^Failed)(failed).error.value)}))
		failed.is_error, failed.error.value = true, text("no such\ttable")
		return u64(uintptr(failed))
	}
	fails_late :: proc "c" () -> u64 {
		gives()
		return fails()
	}
	leaks :: proc "c" () -> u64 {
		gives()
		return leaves_an_object()
	}
	passes_a_skip_on :: proc "c" () -> u64 { // as its `try use` of one that skips does
		why := text("no such\ttable")
		sl_test_skip(why)
		core.release(why)
		return fails()
	}
	folder := folder_for_test()
	defer os.remove_all(folder)
	told := fmt.ctprintf("%s/told", folder)
	hosts: [9]abi.Test_Host
	for host, i in ([9]struct {key: cstring, setup: Body}{
		{"provides", provides}, {"panics", panics}, {"panics late", panics_late}, {"task panics", its_task_panics}, {"skips", skips_it}, {"fails", fails},
		{"fails late", fails_late}, {"passes a skip on", passes_a_skip_on}, {"leaks", leaks},
	}) {
		hosts[i].key.value, hosts[i].setup.value = host.key, host.setup
		hosts[i].error_at = i64(offset_of(Failed, error))
		hosts[i].recorded.value = "provides:1"
	}
	GIVEN :: "ok\t{\"port\":\\t1}\\n\n"
	for example in ([]struct {key: cstring, said, then: string, code: int, out, err: string}{
		{"provides", GIVEN, "", 0, "the run is over\n", ""},
		{"panics", "panic\twent wrong\n", "", 0, "about to panic\n", "tests/a.slop:9: panic: went wrong\n"},
		{"panics late", GIVEN, "", 0, "about to panic\n", "tests/a.slop:9: panic: went wrong\na fixture for the whole run panicked while ending: went wrong\n"},
		{"task panics", GIVEN, "failed\t\n", abi.TEST_HOST_FAILED, "about to panic\n",
		 "tests/a.slop:9: panic: went wrong\na task of a fixture for the whole run panicked, so the run failed: went wrong\n"},
		{"skips", "skip\tno docker\n", "", 0, "", ""},
		{"fails", "err\tno such\\ttable\n", "", 0, "", ""},
		{"fails late", GIVEN, "", 0, "", "a fixture for the whole run failed while ending: no such\ttable\n"},
		{"passes a skip on", "skip\tno such\\ttable\n", "", 0, "", ""},
		{"leaks", GIVEN, "", 99, "", ""},
		{"none", "", "", 1, "", "this program has no fixture none\n"},
	}) {
		input, run := pipe()
		broker, said := pipe()
		functions := [?]abi.Test_Function{{slot = 2}, {slot = 3}}
		functions[0].recorded.value, functions[1].recorded.value = "provides:1", "other:2"
		running := start({
			hosts = hosts[:], arguments = {"--fixture", example.key}, input = input, said = said, flags = {.Cover}, functions = functions[:],
			environment = {{"SLOPPY_SINCE_HOSTS", told}, {"SLOPPY_CHECK_LEAKS", "1"}},
		})
		libc.close(input)
		libc.close(said)
		testing.expect_value(t, line_from(broker), example.said)
		if example.then != "" do testing.expect_value(t, line_from(broker), example.then) // before the run is over
		libc.close(run)
		testing.expect_value(t, line_from(broker), "")
		libc.close(broker)
		ran := end(running)
		testing.expect_value(t, ran.code, example.code)
		testing.expect_value(t, ran.out, example.out)
		ends := example.code == 1 ? "" : example.code == 99 ? "the program's end\nleaked 1 objects\n" : "the program's end\n"
		testing.expect_value(t, ran.err, strings.concatenate({example.err, ends}, context.temp_allocator))
	}
	lines, _ := os.read_entire_file(string(told), context.temp_allocator)
	testing.expect(t, strings.has_prefix(string(lines), "host\tprovides\tprovides:1\tprovides:1 \nhost\tpanics\tprovides:1\t\n"), string(lines))
}

@(test)
what_the_broker_answers :: proc(t: ^testing.T) {
	asks :: proc "c" () -> u64 {
		key := text("database")
		gone := sl_lab_fixture_asked(key)
		core.release(key)
		said := sl_lab_fixture_said()
		libc.printf("%lld %.*s\n", gone, i32(said.len), said.bytes)
		core.release(said)
		return 0
	}
	folder := folder_for_test()
	defer os.remove_all(folder)
	path := fmt.ctprintf("%s/broker", folder)
	broker := libc.socket(.UNIX, .STREAM)
	defer libc.close(broker)
	address := libc.sockaddr_un{sun_family = .UNIX}
	copy(address.sun_path[:], string(path))
	testing.expect(t, libc.bind(broker, (^libc.sockaddr)(&address), size_of(address)) == .OK && libc.listen(broker, 4) == .OK)

	host: abi.Test_Host
	host.key.value, host.made_of.value = "database", "1f"
	tests := []abi.Test{a_test("asks", asks), a_test("asks again", asks)}
	long := strings.repeat("long ", 3000, context.temp_allocator)
	for example in ([]struct {answer, out: string, err: string}{
		{"ok\t{\\n\\t\\\\}\n", "0 {\n\t\\}\nok      asks\n0 {\n\t\\}\nok      asks again\n2 passed, 0 failed\n", ""},
		{fmt.tprintf("ok\t%s\n", long), fmt.tprintf("0 %s\nok      asks\n0 %s\nok      asks again\n2 passed, 0 failed\n", long, long), ""},
		{"skip\tno docker\n", "1 no docker\nSKIP    asks: no docker\n1 no docker\nSKIP    asks again: no docker\n0 passed, 0 failed\n", ""},
		{"err\tno table\n", "1 no table\nok      asks\n1 no table\nok      asks again\n2 passed, 0 failed\n", ""},
		{"panic\twent wrong\n", "1 went wrong\nFAILED  asks\n1 went wrong\nFAILED  asks again\n0 passed, 2 failed\n",
		 "a fixture for the whole run: panic: went wrong\na fixture for the whole run: panic: went wrong\n"},
		// It went away before it answered.
		{"", strings.concatenate({
			"1 the fixtures for this run can't be reached\nok      asks\n1 the fixtures for this run can't be reached\nok      asks again\n",
			"2 passed, 0 failed\n",
		}, context.temp_allocator), ""},
	}) {
		running := start({tests = tests, hosts = {host}, environment = {{"SLOPPY_TEST_BROKER", path}}})
		waiting := posix.pollfd{fd = broker, events = {.IN}}
		if testing.expect(t, posix.poll(&waiting, 1, 10_000) == 1, "nobody asked") {
			asker := libc.accept(broker, nil, nil)
			question := strings.split(strings.trim_suffix(line_from(asker), "\n"), "\t", context.temp_allocator)
			if testing.expect_value(t, len(question), 5) {
				testing.expect_value(t, question[0], "use")
				testing.expect_value(t, question[1], "database")
				testing.expect(t, os.exists(question[2]), "the program")
				testing.expect(t, os.is_dir(question[3]), "the folder it runs in")
				testing.expect_value(t, question[4], "1f")
			}
			libc.write(asker, raw_data(example.answer), len(example.answer))
			libc.close(asker)
		}
		ran := end(running) // which asked once
		testing.expect_value(t, ran.out, example.out)
		testing.expect_value(t, ran.err, fmt.tprintf("%sthe program's end\n", example.err))
	}
	testing.expect(t, strings.has_prefix(run_program({tests = tests[:1]}).out, "1 nothing is keeping fixtures for this run"), "without a broker")
	nowhere := run_program({tests = tests[:1], environment = {{"SLOPPY_TEST_BROKER", "/nowhere/broker"}}})
	testing.expect(t, strings.has_prefix(nowhere.out, "1 the fixtures for this run can't be reached\n"), nowhere.out)
}

@(test)
text_on_a_line_is_as_it_was :: proc(t: ^testing.T) {
	// In a program, as this process may have none of C's streams open: see `start`.
	says_each_and_reads_it_back :: proc "c" () -> u64 {
		for given in ([?]string{"", "plain", "a\tb\nc\rd\\e", "\\n", "\\", "é\x00\xff"}) {
			line: Line
			say_text(line_begin(&line), given)
			said := line_end(&line)
			back := unescaped(said)
			libc.printf(core.text_of(back) == given ? "it was: " : "it wasn't: ")
			libc.fwrite(raw_data(said), 1, len(said), libc.stdout)
			libc.printf("\n")
			core.release(back)
			libc.free(raw_data(said))
		}
		return 0
	}
	ran := run_program({tests = {a_test("says each", says_each_and_reads_it_back)}})
	SAID :: "it was: \nit was: plain\nit was: a\\tb\\nc\\rd\\\\e\nit was: \\\\n\nit was: \\\\\nit was: é\x00\xff\n"
	testing.expect_value(t, ran.out, SAID + "ok      says each\n1 passed, 0 failed\n")
}
