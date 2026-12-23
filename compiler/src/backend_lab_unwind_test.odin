#+build !wasi
package sloppy

import "core:strings"
import "core:testing"

// Whether a guard has to follow a call is what the call says, which every other call of that helper has to say too. A function of the program's
// has to be asked about, whatever a call says.
@(test)
a_guard_is_left_out_where_the_call_says :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	caller :: proc(name, callee: string, no_unwind: bool) -> Lab_Function {
		f := Lab_Function{name = name, result = .I64}
		append(&f.code, Lab_Op{op = .Call, kind = .I64})
		if !no_unwind do append(&f.code, Lab_Op{op = .Guard, target = 3})
		append(&f.code, Lab_Op{op = .Return, a = 0})
		if !no_unwind do append(&f.code, Lab_Op{op = .Unwind})
		symbol := strings.has_prefix(callee, "lab_") ? callee : strings.concatenate({"lab_call_", callee})
		append(&f.calls, Lab_Call{instance = strings.trim_prefix(callee, "lab_"), symbol = symbol, result = .I64, no_unwind = no_unwind})
		return f
	}
	m := Lab_Module{version = 2, tasks = true, functions = {caller("lab_fn_a", "fn_zero", true), caller("lab_fn_b", "fn_zero", true)}}
	testing.expect_value(t, lab_verify(m), "")
	m.functions[0].calls[0].no_unwind, m.functions[1].calls[0].no_unwind = false, false
	testing.expect(t, strings.contains(lab_verify(m), "missing unwind guard"))
	m.functions[0] = caller("lab_fn_a", "fn_zero", false)
	m.functions[1].calls[0].no_unwind = true
	testing.expect_value(t, lab_verify(m), "lab_call_fn_zero: a guard after only some of its calls")
	parts: [2]Lab_Tables
	for &part, i in parts {
		part.imports = make(map[string]^Lab_Call)
		part.imports["lab_call_fn_zero"] = &m.functions[i].calls[0]
	}
	testing.expect(t, !lab_tables_agree(parts[:]))
	m.functions[0] = caller("lab_fn_a", "lab_fn_b", true)
	testing.expect_value(t, lab_verify(m), "lab_fn_b: a function's call without a guard")
}

// A helper that no guard follows is held to it by what its body calls, and what's known by its name not to unwind is held to it by that name.
@(test)
what_no_guard_follows_calls_nothing_that_unwinds :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	helper :: proc(name, symbol: string, no_unwind: bool, called_no_unwind := false) -> string {
		b := lab_entry_begin(name, 1, .Void)
		lab_entry_call(&b, symbol, {0}, .Void)
		f := lab_entry_end(&b, 0)
		f.no_unwind, f.calls[0].no_unwind = no_unwind, called_no_unwind
		return lab_verify_memory(&f)
	}
	for symbol in ([]string{"sl_alloc", "lab_retain", "eq_7"}) do testing.expect_value(t, helper("lab_call_fn_x", symbol, true), "")
	for symbol in ([]string{"sl_panic_soft", "lab_release", "lab_div", "lab_fn_x"}) {
		refused := strings.concatenate({"lab_call_fn_x: no guard follows it, and it calls `", symbol, "`"})
		testing.expect_value(t, helper("lab_call_fn_x", symbol, true), refused)
		testing.expect_value(t, helper("lab_call_fn_x", symbol, false), "")
		testing.expect_value(t, helper("lab_call_fn_x", symbol, true, called_no_unwind = true), "")
		testing.expect(t, helper("eq_7", symbol, false) != "")
	}
	b := lab_entry_begin("lab_call_fn_x", 0, .Void)
	append(&b.fn.calls, Lab_Call{})
	lab_mem_op(&b, .Call_Ptr, .Void, lab_mem_op(&b, .Const, .Obj), 0)
	f := lab_entry_end(&b, 0)
	testing.expect_value(t, lab_verify_memory(&f), "")
	f.no_unwind = true
	testing.expect_value(t, lab_verify_memory(&f), "lab_call_fn_x: no guard follows it, and it calls through a pointer")
}

// What a program makes is held to it, and so is a call that's only C by another name, which has no body to hold.
@(test)
a_marked_call_of_what_unwinds_is_refused :: proc(t: ^testing.T) {
	mark := [?]struct {
		instance, refused: string,
	}{{"", ""}, {"fn_ir_lab_print", "no guard follows a call of `lab_print`"}}
	for m in mark {
		file := new(Source_File)
		file.path, file.text = "marked.slop", `
type Point = { x: int, name: string }
fn main() {
  scope s {
    s.spawn(() => print((Point { x: 1, name: "a" }).name))
  }
}
`
		check_program(file)
		if !testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file)) do return
		p: Lab_IR_Program
		if !testing.expect_value(t, lab_ir_program(file, &p), "") do return
		defer p.gen^ = {}
		found := m.instance == ""
		for &f in p.module.functions do for &call in f.calls do if call.instance == m.instance {
			call.no_unwind = true
			found = true
		}
		testing.expectf(t, found, "nothing calls `%s`", m.instance)
		entries: [dynamic]Lab_Function
		testing.expect_value(t, lab_ir_resolve(&p, &entries), m.refused)
		if m.refused != "" do continue
		held := 0
		for &entry in entries {
			testing.expect_value(t, lab_verify_memory(&entry), "")
			if entry.no_unwind && strings.has_prefix(entry.name, "lab_call_fn_make_") do held += 1
		}
		testing.expectf(t, held > 0, "making a record isn't held to starting no panic")
	}
}
