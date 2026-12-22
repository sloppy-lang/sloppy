#+build wasi
package sloppy

// `main` for the compiler as WebAssembly, built by build_wasm.sh: the commands that read files and report on them, for a page or an editor to
// call. Nothing here starts another program, so there's no `build`, `run`, `test` or `debug`, and nothing keeps running to wait for more requests,
// so no `lsp` or `--watch`.

import "core:fmt"
import "core:os"
import "core:time"

USAGE :: `usage: sloppy check [--time] [--machine] [--stdin-as FILE] [--c-sigs FILE] PATH
       sloppy emit-c [--time] [--tests] PATH
       sloppy emit-ll --c-sigs FILE [--tests] PATH
       sloppy fmt [--check] [PATH | -]
       sloppy lint [--machine] PATH
       sloppy fix PATH
       sloppy doc [--machine] [NAME]
       sloppy reference
       sloppy definition|references|hover|complete [--machine] [--stdin-as FILE] FILE:LINE:COLUMN
       sloppy rename [--machine] [--stdin-as FILE] FILE:LINE:COLUMN NEW_NAME
       sloppy symbols [--machine] [--stdin-as FILE] FILE
       sloppy library-files [--machine]
       sloppy version
This is the compiler as WebAssembly. It checks a program and writes its C, or with --tests the C of its tests, and can't compile that or run it: build, run, test, debug, lsp, sql and install
are the native compiler's.
PATH is a .slop file, or a directory whose .slop files are one program. Without one, fmt covers the whole project, from the sloppy.scoop here or above.`

main :: proc() {
	args := os.args[1:]
	if len(args) < 1 do usage()
	command := args[0]
	// As in main.odin: no memory is freed until the run is over.
	bump: Bump
	context.allocator = bump_allocator(&bump)
	context.temp_allocator = context.allocator
	// WASI has no working directory. Whatever runs this can say where its given directory is, and whole paths then match what they'd be outside.
	if here := os.get_env("PWD", context.allocator); here != "" do os.set_working_directory(here)
	if command == "fmt" do os.exit(run_fmt(args[1:]))
	if command == "doc" do os.exit(run_doc(args[1:]))
	if command == "reference" do os.exit(run_reference())
	if command == "fix" do os.exit(run_fix(args[1:]))
	if command == "lint" do os.exit(run_lint(args[1:]))
	if command == "help" || command == "--help" || command == "-h" do show_help()
	if command == "version" || command == "--version" do show_version()
	if is_query_command(command) do os.exit(run_query(command, args[1:]))
	if command == "emit-ll" do os.exit(run_emit_ll(args[1:]))
	if command != "check" && command != "emit-c" do usage()
	if command == "emit-c" && without_c() {
		fmt.eprintln(NO_C_EMIT)
		os.exit(2)
	}
	path := ""
	show_time := false
	tests := false
	for i := 1; i < len(args); i += 1 {
		switch args[i] {
		case "--time": show_time = true
		case "--machine": machine = true
		case "--tests":
			if command != "emit-c" do usage()
			tests = true
		case "--stdin-as":
			if i + 1 >= len(args) do usage()
			i += 1
			set_stdin_as(args[i])
		case "--c-sigs":
			if command != "check" || i + 1 >= len(args) do usage()
			i += 1
			if !check_with_c_sigs(args[i]) do os.exit(1)
		case:
			if path != "" do usage()
			path = args[i]
		}
	}
	if path == "" do usage()
	file := load_file(program_path(path))
	started := time.tick_now()
	check_program(file)
	if command == "check" do ask_rules_to_check(file)
	else do run_pending_rules(file)
	if command == "check" {
		check_externs(file)
		if !program_has_errors(file) do check_as_built(file)
		if show_time do fmt.eprintfln("%v", time.tick_since(started))
		say_not_built()
		stop_on_errors(file)
		return
	}
	stop_on_errors(file)
	c_source := generate_c(file, tests ? .Tests : .Program)
	stop_on_errors(file)
	if show_time do fmt.eprintfln("checked and generated in %v", time.tick_since(started))
	fmt.print(c_source)
}
