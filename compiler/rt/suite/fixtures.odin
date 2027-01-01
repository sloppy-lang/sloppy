package suite

import "base:intrinsics"

import "../abi"
import "../core"
import "../libc"
import "../tasks"

// A fixture for a test runs as a task of its own, which waits at `provide` until the test that asked for it is over.
@(private = "file")
Fixture :: struct {
	using task: abi.Closure, // first, as the task is called with it
	of:         ^abi.Test_Fixture,
	next:       ^Fixture, // another that some test has used
	using use:  Use,
}

// By one test, and all zeros between tests.
@(private = "file")
Use :: struct {
	scope:          ^tasks.Scope, // which the task is in
	running:        ^tasks.Task, // that task, which is where `provide` and `skip` are said
	ready, finish:  ^tasks.Channel, // each only ever closed: once the test can go on, and once it's over
	previous:       ^Fixture, // the one that was ready before it, so that they end the other way around
	is_ready:       bool,
	value:          ^abi.Object, // what it provides, in the box of a `Result`
	panic:          ^abi.String,
	skip:           cstring,
	tasks_panicked: bool, // one of the tasks in the scope that it provides from, while the test had it or as that scope ended
	failed:         bool, // and so the test has
}

@(private = "file")
fixtures: ^Fixture // all that have been used
@(private = "file")
last_ready: ^Fixture

// `use(name)`: the first time in a test the fixture starts, and each time it waits until that's ready. It gives what the fixture provides, or what it failed
// with.
@(export)
sl_lab_fixture_use :: proc "c" (of: ^abi.Test_Fixture) -> ^abi.Object {
	fixture := fixtures
	for fixture != nil && fixture.of != of do fixture = fixture.next
	if fixture == nil {
		fixture = (^Fixture)(libc.calloc(1, size_of(Fixture)))
		if fixture == nil do libc.abort()
		fixture.refs, fixture.flags = 1, {.Immortal}
		fixture.fn.value = rawptr(run_fixture)
		fixture.of, fixture.next = of, fixtures
		fixtures = fixture
	}
	if fixture.scope == nil {
		fixture.ready, fixture.finish = tasks.sl_chan_new(1, 1, drop_channel), tasks.sl_chan_new(1, 1, drop_channel)
		fixture.scope = tasks.sl_scope_new()
		tasks.sl_scope_spawn(fixture.scope, &fixture.task)
	}
	wait_for_close(fixture.ready)
	if fixture.panic != nil {
		core.retain(fixture.panic)
		tasks.sl_panic_string_soft(of.name.value, fixture.panic)
	}
	if fixture.skip != nil do keep(&skip_reason, string(fixture.skip))
	if fixture.value == nil {
		// It panicked, which has just been passed on, or it was cancelled, which only the end of a test does.
		if tasks.sl_unwinding == .None do tasks.sl_panic_soft(of.name.value, "this fixture ended without providing anything")
		return nil
	}
	core.retain(fixture.value)
	return fixture.value
}

// `provide x`, with `x` as its `Result`. It waits until the test is over, and being cancelled comes out of this too.
@(export)
sl_lab_fixture_provide :: proc "c" (value: ^abi.Object) -> i64 {
	fixture := fixture_here()
	core.retain(value)
	now_ready(fixture, value)
	wait_for_close(fixture.finish)
	return 0
}

// `provide x` as the last statement of a `scope`, whose body then goes on. A panic among the scope's tasks doesn't end this while the test still uses what it
// was given. That panic comes out at the scope's end, and fails the test.
@(export)
sl_lab_fixture_hold :: proc "c" (value: ^abi.Object) -> i64 {
	fixture := fixture_here()
	core.retain(value)
	now_ready(fixture, value)
	held := tasks.sl_defer_begin()
	wait_for_close(fixture.finish)
	tasks.sl_defer_end(held)
	if tasks.sl_task_interrupted() do fixture.tasks_panicked = true
	return 0
}

// What the function of such a fixture returns at its end: nothing, as what it provided has been taken.
@(export)
sl_lab_fixture_held :: proc "c" () -> ^abi.Object {
	return nil
}

// `skip "why"` in a fixture, which every test that uses it says instead of how it went.
@(export)
sl_lab_fixture_skip :: proc "c" (why: ^abi.String) -> i64 {
	keep(&fixture_here().skip, core.text_of(why))
	return 0
}

// The end of the scope that a fixture provides from. Once the test is over, or the run for a fixture for that, the scope's tasks have `ns` to end in. One
// that's late, or that panicked, fails the test, or the run. `early` is a way out other than the scope's end.
@(export)
sl_lab_fixture_scope_end :: proc "c" (scope: ^tasks.Scope, early, ns: i64, name: ^abi.String) -> i64 {
	said: [256]u8
	libc.snprintf(raw_data(said[:]), len(said), "%.*s", i32(name.len), name.bytes)
	tasks_panicked, failed := &host.tasks_panicked, &host.failed
	if fixture := fixture_here(); fixture != nil do tasks_panicked, failed = &fixture.tasks_panicked, &fixture.failed
	switch abi.Scope_End(tasks.sl_scope_end_within(scope, early != 0, ns, cstring(raw_data(said[:])))) {
	case .Ended:
	case .Late: failed^ = true
	case .Task_Panicked: tasks_panicked^ = true
	}
	return 0
}

// The one whose body the current task runs.
@(private = "file")
fixture_here :: proc "contextless" () -> ^Fixture {
	here := tasks.sl_current_task()
	for fixture := fixtures; fixture != nil; fixture = fixture.next do if fixture.running == here do return fixture
	return nil
}

@(private = "file")
now_ready :: proc "contextless" (fixture: ^Fixture, value: ^abi.Object) {
	fixture.is_ready = true
	fixture.value = value
	fixture.previous = last_ready
	last_ready = fixture
	tasks.sl_chan_close(fixture.ready)
}

@(private = "file")
wait_for_close :: proc "contextless" (channel: ^tasks.Channel) {
	nothing: u8
	tasks.sl_chan_recv(channel, &nothing)
}

@(private = "file")
drop_channel :: proc "c" (channel: ^abi.Object) {
	nothing: u8
	for tasks.sl_chan_pop((^tasks.Channel)(channel), &nothing) {}
}

when ODIN_ARCH == .wasm32 {
	@(private = "file")
	run_fixture :: proc "c" (task: u64) -> u64 {
		run_setup((^Fixture)(uintptr(task)))
		return 0
	}
} else {
	@(private = "file")
	run_fixture :: proc "c" (task: ^abi.Closure) -> abi.Unit {
		run_setup((^Fixture)(task))
		return 0
	}
}

@(private = "file")
run_setup :: proc "contextless" (fixture: ^Fixture) {
	fixture.running = tasks.sl_current_task()
	result := (^abi.Object)(uintptr(fixture.of.setup.value()))
	switch tasks.sl_unwinding {
	case .None:
		// One that ended without `provide` gives what it returned.
		if !fixture.is_ready {
			now_ready(fixture, result)
			return
		}
	case .Cancel: if !fixture.is_ready do now_ready(fixture, nil)
	case .Panic:
		why := tasks.sl_take_panic()
		if !fixture.is_ready {
			fixture.panic = why
			now_ready(fixture, nil)
			break
		}
		name := fixture.of.name.value
		if fixture.tasks_panicked {
			libc.fprintf(libc.stderr, "a task of the fixture %s panicked, so the test failed: %.*s\n", name, i32(why.len), why.bytes)
			fixture.failed = true
		} else {
			libc.fprintf(libc.stderr, "the fixture %s panicked while ending, which doesn't change how the test went: %.*s\n", name, i32(why.len), why.bytes)
		}
		core.release(why)
	}
	core.release(result)
}

// After each test, whichever way it went. The last to be ready ends first, as it may be using the others. Gives whether none of them failed it.
@(private)
end_fixtures :: proc "contextless" () -> bool {
	if last_ready == nil do return true
	fine := true
	held := tasks.sl_defer_begin()
	for last_ready != nil {
		fixture := last_ready
		last_ready = fixture.previous
		fixture.scope.owner = tasks.sl_current_task()
		tasks.sl_chan_close(fixture.finish)
		tasks.sl_scope_end(fixture.scope, false)
		if fixture.failed do fine = false
		for object in ([?]^abi.Object{fixture.value, fixture.ready, fixture.finish, fixture.scope, fixture.panic}) do core.release(object)
		libc.free(rawptr(fixture.skip))
		fixture.use = {}
	}
	tasks.sl_defer_end(held)
	return fine
}
