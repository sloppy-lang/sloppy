#+build !wasi
package sloppy

import "core:strings"
import "core:testing"
import "../opt"

// What the compiler does with a module before our own optimizer goes over it. What that does is tested with it, in opt/.

@(private = "file")
two_functions :: proc(t: ^testing.T, arena: ^opt.Arena) -> Lab_ABI_Module {
	functions, problem := opt.parse_lab(
		`
lab_fn_a(i64) i64
   0  arg 0: i64
   1  return %0
lab_fn_b(i64) i64
   0  arg 0: i64
   1  call lab_fn_a(%0) i64
   2  return %1
`,
		arena,
	)
	testing.expect(t, problem == nil, problem.? or_else "")
	return {version = LAB_ABI, inst_size = size_of(Lab_ABI_Inst), functions = functions}
}

@(test)
the_optimizer_is_only_for_a_module_without_lines :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	arena: opt.Arena
	defer opt.arena_clear(&arena)
	given := two_functions(t, &arena)
	goes_over :: proc(t: ^testing.T, given: Lab_ABI_Module, asked: Lab_Optimize, loc := #caller_location) -> bool {
		o: Lab_Optimized
		defer lab_optimize_end(&o)
		module := given
		testing.expect_value(t, lab_optimize(&o, asked, &module, 4), "", loc)
		testing.expect(t, o.any == (raw_data(module.functions) != raw_data(given.functions)), "it's the module that was given, or that wasn't", loc = loc)
		if o.any do for f in module.functions do testing.expect(t, f.file == nil && f.name == nil, "the lines are still there", loc = loc)
		return o.any
	}
	testing.expect(t, !goes_over(t, given, {}), "nothing was asked for")
	testing.expect(t, goes_over(t, given, {passes = "read"}))
	given.functions[1].file, given.functions[1].name = "a.slop", "b"
	testing.expect(t, !goes_over(t, given, {passes = "read"}), "it has lines")
	testing.expect(t, goes_over(t, given, {passes = "read", drop_lines = true}))
	testing.expect(t, given.functions[1].file == "a.slop", "what was given lost its lines")
}

@(test)
a_pass_that_there_is_not_is_told :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	arena: opt.Arena
	defer opt.arena_clear(&arena)
	module := two_functions(t, &arena)
	module.functions[0].file = "a.slop" // even where nothing goes over it
	o: Lab_Optimized
	defer lab_optimize_end(&o)
	said := lab_optimize(&o, {passes = "read,nonsense"}, &module, 4)
	testing.expectf(t, strings.contains(said, "`nonsense`"), "it says %q", said)
}
