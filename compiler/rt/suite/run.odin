package suite

import "../abi"
import "../core"
import "../libc"

// Set by an `assert` directly in a test's `for`, which goes on to the next item, so the test fails once its body is over. Without tasks, every `assert` in the
// body sets it.
@(export)
sl_test_failed: bool

// Why the running test is skipped, or nil. It's said instead of how the test went.
@(private)
skip_reason: cstring

// How often each test runs, by `--repeat`, and how the runs of this one have gone.
@(private)
repeats := 1
@(private)
runs: struct {
	ran, failed: i32,
}

// The line of its `.feature` file that the running scenario is at, as a failure says it.
@(private = "file")
step: cstring

// `skip "why"` in a test.
@(export)
sl_test_skip :: proc "c" (why: ^abi.String) {
	keep(&skip_reason, core.text_of(why))
}

// Before each line of a scenario.
@(export)
sl_test_step :: proc "c" (at: ^abi.String) {
	keep(&step, core.text_of(at))
}

// What `?` in a test says when it fails: nothing, once a fixture has skipped the test.
@(export)
sl_test_error_write :: proc "c" (text: ^abi.String, newline: bool) {
	if skip_reason == nil do core.sl_stderr_write(text, newline)
	else do core.release(text)
}

// Has `kept` hold a copy of this text in place of what it held.
@(private)
keep :: proc "contextless" (kept: ^cstring, text: string) {
	forget(kept)
	kept^ = libc.strndup(cstring(raw_data(text)), len(text))
}

@(private)
forget :: proc "contextless" (kept: ^cstring) {
	libc.free(rawptr(kept^))
	kept^ = nil
}

// Runs the test, as many times as `--repeat` says.
@(private)
run :: proc "contextless" () -> Outcome {
	passed := true
	runs = {}
	if why := test.skipped.value; why != nil do keep(&skip_reason, string(why))
	else do passed = repeated() if repeats > 1 else once()
	if skip_reason != nil {
		if libc.getenv("SLOPPY_TEST_NO_SKIPS") == nil do return .Skipped
		libc.fprintf(libc.stderr, "skipped, which --no-skips makes a failure: %s\n", skip_reason)
		return .Failed
	}
	if passed do return .Passed
	return .Flaky if 0 < runs.failed && runs.failed < runs.ran else .Failed
}

// A test with a timeout runs somewhere that can be stopped partway, as the tests after it still have to run.
@(private)
once :: proc "contextless" () -> bool {
	return timed() if test.timeout_ms > 0 else here()
}

// Runs the test in this process. A skip ends it as a failure does, and isn't one.
@(private)
here :: proc "contextless" () -> bool {
	passed := run_seeds(body) if core.SIM && .Sim in test.flags else body()
	passed ||= skip_reason != nil
	if !passed && step != nil do libc.fprintf(libc.stderr, "%s\n", step)
	forget(&step)
	return passed
}

// The test's body once, and the end of whatever it started.
@(private = "file")
body :: proc "c" () -> bool {
	test.body.value()
	passed := !sl_test_failed
	sl_test_failed = false
	if with_tasks := program.tasks.value; with_tasks != nil do passed = with_tasks.finish(passed)
	core.sl_clock_release()
	return passed
}
