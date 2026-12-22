#+build !wasi
package sloppy

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"

// `sloppy test` in a strict build. Each test's body is lowered as an ordinary function of no arguments, a test fails by panicking, and the kit's
// tests.o (runtime/sl_tests.c) is the program's `main`: it reads `sl_test_rows`, a table this writes as data, and runs what the command line
// chooses, saying what stock's generated `main` says. `sl_tests_begin` and `sl_tests_end` are what a program's `main` does around its body.
//
// What the table can't say yet is refused here, before anything is lowered: see `lab_test_refusal`.

// What a strict test program can't do yet, said once and plainly.
@(private = "file")
lab_test_refusal :: proc(options: Options) -> string {
	return ""
}

lab_ir_test_build :: proc(file: ^Source_File, path, runtime: string, options: Options) -> string {
	if why := lab_test_refusal(options); why != "" {
		fmt.eprintln(backend_problem("IR-only test", why))
		os.exit(1)
	}
	if since_identities_out != "" {
		// The child `--since` starts, which lowers every function someone wrote and says what each is: see `lab_cover_finish`. What a build
		// remembers of its passes is for the tests alone.
		test_since, test_cover, since_everything = true, true, true
		lab_ir_passes_path = ""
	}
	// As emit_test_main: asking for tests none of which there are is a mistake, whichever way the program is built.
	asked_for := 0
	for d in c.user_ast.tests {
		in_files := len(test_files) == 0
		for name in test_files do in_files = in_files || name == filepath.base(path_at(file, d.pos.offset))
		if in_files && strings.contains(d.name, test_filter) && tags_choose(d.tags) do asked_for += 1
	}
	if asked_for == 0 && (test_filter != "" || len(test_tags) + len(test_except_tags) > 0) {
		known := make(map[string]bool, context.temp_allocator)
		for d in c.user_ast.tests do for tag in d.tags do known[tag] = true
		message, help := nothing_chosen(known)
		report(file, Pos{0, 1, 1}, 1, message, help)
		stop_on_errors(file)
	}
	// A program with a `sim test` has the simulation in its runtime and libraries: see `lab_sim`.
	for d in c.user_ast.tests do lab_sim = lab_sim || d.is_sim
	defer lab_sim = false
	roots := make([]Lab_Test_Root, len(c.user_ast.tests))
	for d, i in c.user_ast.tests do roots[i] = {decl = d, f = lab_test_fn(d, i)}
	lab_testing, lab_test_roots = true, roots
	defer lab_testing, lab_test_roots = false, nil
	// What a build remembers of its passes is for the program from `main`, not this one.
	if lab_ir_passes_path != "" do lab_ir_passes_path = fmt.aprintf("%s-tests", lab_ir_passes_path)
	// The child `--since` starts writes no program, and the one that started it can be holding this one's directory.
	output := since_identities_out != "" ? "" : fmt.aprintf("%s-tests", ir_run_path(path, runtime, options))
	if err := lab_ir_build(file, runtime, options.lab_plugin, output, options.show_time, options.release); err != "" {
		if err == LAB_IR_REPORTED || program_has_errors(file) do stop_on_errors(file)
		fmt.eprintln(backend_problem("IR-only build", err))
		os.exit(1)
	}
	return output
}

// The kit's runner, which a strict test program links in place of a `main` of its own (without tasks, its build of SL_TESTS_ALONE),
// runtime/counters.c with it where it measures, and
// runtime/any.c where something reached calls `any`.
lab_ir_test_objects :: proc(p: ^Lab_IR_Program, kit: ^Lab_Kit, objects: ^[dynamic]string) -> string {
	if !lab_testing do return ""
	if stamp, known := lab_kit_stamp(kit, "tests.id"); !known {
		expected := fmt.tprintf("%s:%s:%s:%s", sha256_hex(transmute([]u8)RUNTIME_H), sha256_hex(transmute([]u8)TASKS_LIB.h), sha256_hex(transmute([]u8)SL_TESTS_C),
		                        sha256_hex(transmute([]u8)SNAPSHOT_C))
		if !lab_kit_stamp_right(kit, "tests.id", stamp, expected) do return "missing or stale tests runtime; run prepare29.py"
	}
	// One that measures may have no tasks (see lab_ir_test_seed), and its runner then has nothing of them.
	append(objects, fmt.aprintf("%s/%s", kit.runtime, p.gen.tasks ? "tests.o" : "tests-alone.o"))
	// `--bench` and `--counters` measure with runtime/counters.c, which no other program has.
	if test_bench || test_counters {
		if stamp, known := lab_kit_stamp(kit, "counters.id"); !known {
			expected := fmt.tprintf("%s:%s", sha256_hex(transmute([]u8)COUNTERS_C), sha256_hex(transmute([]u8)COUNTERS_H))
			if !lab_kit_stamp_right(kit, "counters.id", stamp, expected) do return "missing or stale counters runtime; run prepare29.py"
		}
		append(objects, fmt.aprintf("%s/counters.o", kit.runtime))
	}
	if !lab_ir_any_used(p) do return ""
	// Stock can't build this either: any.c needs the simulation, which only a program with a `sim test` has.
	if !lab_sim do return "unsupported: `any` is called, and the program has no `sim test` for it to make values in"
	if stamp, known := lab_kit_stamp(kit, "any.id"); !known {
		expected := fmt.tprintf("%s:%s:%s", sha256_hex(transmute([]u8)RUNTIME_H), sha256_hex(transmute([]u8)TASKS_LIB.h), sha256_hex(transmute([]u8)ANY_C))
		if !lab_kit_stamp_right(kit, "any.id", stamp, expected) do return "missing or stale any.o; `compiler/kit/build.sh` builds it"
	}
	append(objects, fmt.aprintf("%s/any.o", kit.runtime))
	return ""
}

// Whether something reached calls `any`, which is what stock's `any_used` says: one of the built-ins it draws with was lowered.
lab_ir_any_used :: proc(p: ^Lab_IR_Program) -> bool {
	for _, inst in p.gen.ir_only.builtins {
		if inst.f.pkg == c.prelude && inst.f.owner == nil && strings.has_prefix(inst.f.name, "$any") && inst.f.name != "$anyNearest" do return true
	}
	return false
}

SL_TESTS_C :: #load("../runtime/sl_tests.c", string)
