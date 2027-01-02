#+build wasi
package sloppy

// What resolution and packing reach that the compiler built for WebAssembly does without: it lowers on its one thread, writes no object
// and builds and runs no test program itself (see `emit-ll` in backend_lab_ll_build.odin). The native build's are in backend_lab_ir_helpers.odin,
// backend_lab_plugin.odin, backend_lab_tests.odin and backend_lab_sanitize.odin.

Lab_Writing :: struct {}

lab_ir_write_early :: proc(p: ^Lab_IR_Program, w: ^Lab_Writing, object: string) {}

// Builds the helpers of named calls, in order, as the native build does on one thread.
lab_ir_helpers :: proc(p: ^Lab_IR_Program, jobs: []Lab_IR_Job, bodies: ^map[string]^Lab_Function, made: ^map[string]bool,
                       entries: ^[dynamic]Lab_Function, parts: ^[dynamic][]Lab_Function, writer: ^Lab_Writing) -> string {
	p.helpers = {len(jobs), 0, 0}
	for &j in jobs {
		if why := lab_ir_helper(p, &j, bodies^, made, entries); why != "" do return why
	}
	return ""
}

lab_break_release :: proc(f: ^Lab_Function, code: []Lab_ABI_Inst, lines: [^]u32, names: []Lab_ABI_Name) -> ([]Lab_ABI_Inst, [^]u32) {
	return code, lines
}

lab_con_cover_enter :: proc(g: ^Gen, call: ^Lab_Call) -> ^Lab_Function {return nil}

// What a build's imports (backend_lab_ir_imports.odin) reach of the kit and its preparation, which the compiler for WebAssembly hasn't
// got: it prepares nothing, has no kit and builds no sanitized or simulated program. `emit-ll` checks a program's own `extern`s of system
// headers against the facts its table has for wasm32 (lab_ll_system_prepared), and refuses the program's own C.
Lab_Kit :: struct {}

lab_sanitizer: string
lab_sim: bool

lab_kit_variant :: proc() -> string {return ""}
lab_ir_prepared_sanitized :: proc() -> []string {return nil}
lab_ir_target_flags :: proc() -> (flags: []string, problem: string) {return nil, ""}
kit_prepared_root :: proc() -> string {return ""}
kit_carried_clang :: proc() -> string {return ""}
kit_target_packages :: proc(names: []string) -> (flags: []string, held: bool) {return nil, false}
kit_target_why :: proc() -> string {return ""}
kit_lacks :: proc(file: string) -> (not_there, help: string) {return "", ""}
lab_target_lacks :: proc(name: string) -> string {return ""}

lab_kit_file_digest :: proc(kit: ^Lab_Kit, path: string) -> (digest: string, ok: bool) {return "", false}

kit_prepare_link :: proc(runtime: string, pkg: ^Package, l: Link_Decl, dir, root: string, declared: []string, kit: ^Lab_Kit) -> (p: Lab_IR_Prepared, why: string) {
	return p, "the page can't compile C"
}

kit_prepare_header :: proc(runtime: string, pkg: ^Package, l: Link_Decl, dir, root: string, system: bool, kit: ^Lab_Kit) -> (p: Lab_IR_Prepared, why: string) {
	return p, "the page can't compile C"
}

kit_included :: proc(p: ^Lab_IR_Prepared, at: string) -> bool {return false}

// A C macro is called through an entry compiled for the program, which the page would have to compile.
kit_macro_entries :: proc(macros: []Lab_IR_Macro, prepared: []Lab_IR_Prepared, names: ^map[^Fn_Decl]string) -> (made: []Lab_IR_Prepared, why: string) {
	return made, tprintf("unsupported in emit-ll: `%s` is a C macro, which takes an entry compiled for the program", macros[0].decl.name)
}

// The compiler for WebAssembly has no kit: its `check` compares a program's `extern`s with the page's table, given one (check_externs).
check_externs_with_kit :: proc() {}
