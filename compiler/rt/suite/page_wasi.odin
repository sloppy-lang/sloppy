package suite

import "../libc"

foreign import page "sloppy"

// What runs the module gives these (site/src/program.ts).
@(private, default_calling_convention = "c")
foreign page {
	// What a fixture for the whole run answers, whose host is another instance of the module, which is started if it hasn't been. It writes as much as there's
	// room for, and gives how long the whole of it is.
	fixture :: proc(key: cstring, answer: [^]u8, room: i32) -> i32 ---
	// What a host provides, or why a test was skipped.
	tell :: proc(text: [^]u8, length: i32) ---
	// Whether the run has ended.
	over :: proc() -> i32 ---
	// Runs the test of this row in another instance, started with `--timed` and the row, and gives up on that when its time is up. It's 0 if the test passed, 1
	// if it failed and 2 if it was still running. `said` is why it skipped, and is empty if it didn't.
	@(link_name = "timed")
	timed_elsewhere :: proc(row, limit_ms: i32, said: [^]u8, room: i32) -> i32 ---
}

@(private)
timed :: proc "contextless" () -> bool {
	said: [4096]u8
	flush()
	row := (uintptr(test) - uintptr(program.tests.first.value)) / size_of(test^)
	went := timed_elsewhere(i32(row), i32(min(test.timeout_ms, i64(max(i32)))), raw_data(said[:]), len(said) - 1)
	if went == 2 do libc.fprintf(libc.stderr, "this test took longer than its timeout of %s\n", test.timeout.value)
	if said[0] != 0 do keep(&skip_reason, string(cstring(raw_data(said[:]))))
	return went == 0
}

// What that other instance does. Its exit code says how the test went.
@(private)
run_for_another :: proc "contextless" (row: cstring) -> i32 {
	at := libc.strtoll(row, nil, 10)
	if at < 0 || at >= program.tests.count do return 1
	test = &program.tests.first.value[at]
	passed := here()
	if skip_reason != nil do tell(([^]u8)(skip_reason), i32(len(skip_reason)))
	flush()
	return 0 if passed else 1
}

// Nothing here is started with what asks for these.
@(private)
repeated :: proc "contextless" () -> bool {return once()}
@(private)
machine_start :: proc "contextless" () {}
@(private)
cover_start :: proc "contextless" () {}
@(private)
cover_leave :: proc "contextless" (path: cstring) {}
@(private)
cover_left :: proc "contextless" (name: string) -> bool {return false}
@(private)
cover_say :: proc "contextless" (kind, name: cstring, passed: bool) {}
@(private)
cover_say_hosted :: proc "contextless" (key, host: cstring) {}
