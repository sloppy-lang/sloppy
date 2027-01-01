#+build !wasi
package sloppy

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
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

// Two workers may save the same link input and ask for the same module
// name. Each capture must still be usable without the original files.
@(test)
writers_can_save_the_same_program_together :: proc(t: ^testing.T) {
	arena: opt.Arena
	defer opt.arena_clear(&arena)
	context.allocator = opt.arena_allocator(&arena)
	dir, err := os.make_directory_temp("", "lab-save-*", context.allocator)
	if !testing.expect_value(t, err, nil) do return
	defer os.remove_all(dir)
	Save :: struct {
		dir, object, input: string,
		view: Lab_ABI_Module,
		optimized: Lab_Optimized,
	}
	s := Save{dir = dir, object = fmt.aprintf("%s/part.o", dir), input = fmt.aprintf("%s/other.o", dir), view = two_functions(t, &arena)}
	defer lab_optimize_end(&s.optimized)
	if !testing.expect_value(t, lab_optimize(&s.optimized, {passes = "inline,lower", checked = true}, &s.view, 1), "") do return
	input := strings.repeat("shared\x00", 32768)
	if !testing.expect_value(t, os.write_entire_file(s.input, input), nil) do return
	if !testing.expect_value(t, os.write_entire_file(s.object, "made"), nil) do return
	problem := opt.each(12, 4, &s, proc(s: ^Save, i, thread: int) -> opt.Problem {
		return lab_save_in(s.dir, &s.view, "lab_emit_release_parts_with", {s.object}, true, "", {s.input}, &s.optimized)
	})
	if !testing.expect_value(t, problem, nil) do return
	testing.expect_value(t, os.remove(s.input), nil)
	testing.expect_value(t, os.remove(s.object), nil)
	modules, _ := filepath.glob(fmt.aprintf("%s/*.lab", dir))
	testing.expect_value(t, len(modules), 12)
	files, _ := filepath.glob(fmt.aprintf("%s/files/*", dir))
	if !testing.expect_value(t, len(files), 1) do return
	bytes, failed := os.read_entire_file(files[0], context.allocator)
	testing.expect_value(t, failed, nil)
	testing.expect(t, string(bytes) == input)
	for path in modules {
		file: opt.Module_File
		defer opt.arena_clear(&file.arena)
		if !testing.expect_value(t, opt.load_module(path, &file), nil) do continue
		names, optimized := file.called.narrow.?
		testing.expect(t, optimized && len(names) == 0)
		testing.expect_value(t, file.called.objects[0], opt.Written{"part.o", 4, opt.hash_of(transmute([]u8)string("made"))})
		testing.expect_value(t, fmt.aprintf("%s/%s", dir, file.called.others[0]), files[0])
		testing.expect(t, slice.equal(opt.pack_module(&file.module, file.called), opt.pack_module(&s.view, file.called)))
	}
}
