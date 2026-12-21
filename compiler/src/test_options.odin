package sloppy

// What `sloppy test` asks of a test program: which tests, what it measures, how many times, and what's said of its fixtures. Apart from
// codegen.odin so it outlives the C generator.

// How long a fixture's scope has to end in once its test is over: past the 5 s a server's requests get to drain by default, and under the 10 s the broker gives a
// host for the whole run to end, which leaves its `defer`s the rest.
FIXTURE_SCOPE_END_NS: i64 : 8_000_000_000 // an `i64`, as the compiler built for wasm has a 32-bit `int`

// `sloppy test --only text`: the tests with this in their names.
test_filter: string

// `sloppy test --counters` and `--bench`: a test program with runtime/counters.c in it, which no other program has. See emit_test_main.
test_counters: bool
test_bench: bool

// `sloppy test --repeat N`, which the program is built for when N is more than 1, and told N when it runs. See emit_repeat_runtime.
test_repeat: int

LEAK_CHECK :: `  if (getenv("SLOPPY_CHECK_LEAKS") && sl_live_objects() != 0) {
    sl_report_leaks();
    return 99;
  }
`

since_instance :: proc(f: ^Fn_Info) {
	_ = instance(f, nil, nil)
}

// Whether the last pass made `f` for some types, which a generic function nothing calls never is.
since_was_made :: proc(f: ^Fn_Info) -> bool {
	if f in g.plain_instances do return true
	for _, inst in g.instances do if inst.f == f || inst.f.specialization != nil && inst.f.specialization.template == f do return true
	return false
}
