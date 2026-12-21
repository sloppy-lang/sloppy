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
