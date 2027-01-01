#+build !wasi
package sloppy

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

// `sloppy test` in a build. Each test's body is lowered as an ordinary function of no arguments, a test fails by panicking, and the program's `main` gives
// the runtime's runner (rt/suite) a table of them, which runs what the command line chooses: see backend_lab_tests_table.odin.

// Builds the test program and gives its path, or says why it can't and exits.
lab_ir_test_build :: proc(file: ^Source_File, path, runtime: string, options: Options) -> string {
	if since_identities_out != "" {
		// The child `--since` starts, which lowers every function someone wrote and says what each is: see `lab_cover_finish`. What a build
		// remembers of its passes is for the tests alone.
		test_since, test_cover, since_everything = true, true, true
		lab_ir_passes_path = ""
	}
	// Asking for tests none of which there are is a mistake.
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
	// A program with a `sim test` has the simulation in its runtime and libraries: see `lab_sim`. So has one that calls `any`, which draws from a simulated test's
	// seed, and says so where there's none.
	lab_sim = c.calls_any
	for d in c.user_ast.tests do lab_sim ||= d.is_sim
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
