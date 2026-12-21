package sloppy

import "core:fmt"
import "core:os"

// `sloppy emit-ll --c-sigs FILE [--tests] PATH`: the program as LLVM IR in text for wasm32, from the lowering a strict build has, for the
// playground to compile in the page (see backend_lab_ll_build.odin). FILE is clang's `define` and `declare` lines for the runtime compiled
// for wasm32, which site/toolchain.sh writes. With `--tests`, the file's tests as the program that runs them, as `sloppy test` builds it
// strictly (backend_lab_tests_table.odin), linked with the runner, runtime/sl_tests.c, in place of a `main`. The same in the compiler for
// WebAssembly as here.
// Whether this run is `emit-ll`'s: see mapped.odin, where the page's compiler takes a package it made as `emit-c` there does.
lab_ll_emitting: bool

run_emit_ll :: proc(args: []string) -> int {
	path, sigs_path := "", ""
	tests := false
	for i := 0; i < len(args); i += 1 {
		switch args[i] {
		case "--c-sigs":
			if i + 1 >= len(args) do usage()
			i += 1
			sigs_path = args[i]
		case "--machine": machine = true
		case "--tests": tests = true
		case:
			if path != "" do usage()
			path = args[i]
		}
	}
	if path == "" || sigs_path == "" do usage()
	text, err := os.read_entire_file(sigs_path, context.allocator)
	if err != nil {
		fmt.eprintfln("sloppy: can't read %s", sigs_path)
		return 1
	}
	sigs := lab_ll_c_sigs(string(text))
	ir_only_build, lab_ll_emitting = true, true
	file := load_file(program_path(path))
	check_program(file)
	lab_ir_rules(file)
	if !program_has_errors(file) do walk_concrete(file, program = !tests, tests = tests)
	stop_on_errors(file)
	if tests {
		// A `sim test` runs in the simulation, which the page's runtime isn't built with.
		for d in c.user_ast.tests do if d.is_sim {
			fmt.eprintln("sloppy: emit-ll: unsupported in emit-ll: a `sim test`")
			return 1
		}
		// As lab_ir_test_build sets a strict test build up, without the kit, the files or the choice of tests, which the runner makes as it runs.
		roots := make([]Lab_Test_Root, len(c.user_ast.tests))
		for d, i in c.user_ast.tests do roots[i] = {decl = d, f = lab_test_fn(d, i)}
		lab_testing, lab_test_roots = true, roots
	}
	defer if tests do lab_testing, lab_test_roots = false, nil
	// What's left of the rules is asked as lab_ll_build goes: by a program of rules written as IR too, which this compiler answers with the
	// kit's, where it can start one, and the page by running it (rule_asks.odin).
	lab_ll_sigs = &sigs
	out, problem := lab_ll_build(file, &sigs)
	// The page answers, and asks again: see site/src/worker.ts.
	if problem == LAB_LL_WAITING {
		fmt.eprintfln("sloppy: emit-ll: %s", problem)
		return 3
	}
	if problem != "" {
		fmt.eprintfln("sloppy: emit-ll: %s", problem)
		return 1
	}
	fmt.print(out)
	return 0
}
