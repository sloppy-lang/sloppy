package sloppy

import "core:strings"

// Functions that keep their caller's place, which a panic in them names.
lab_callers_place :: proc(f: ^Fn_Info) -> bool {
	if f == nil do return false
	if about_caller(f) do return true
	if f.library != "prelude" || f.decl == nil || f.decl.body == nil || f.owner == nil do return false
	return f.owner.name == "List" && f.name == "$item" || f.owner.name == "MutList" && f.name == "$item"
}

// A checked operation with a fixed source site cannot stand in for one
// that names a dynamic caller. Allow ordinary calls and known site-free
// imports here. A nested about-caller call explicitly restores sl_at.
// Arithmetic is given the caller's place instead (`caller_checks`), and
// only what isn't is refused.
lab_caller_safe :: proc(l: ^Lab_Lowering) -> bool {
	for exit in l.exits do if !exit.bounded_step && l.fn.code[exit.at].op != .Guard do return false
	for ins in l.fn.code do if ins.op == .Div || ins.op == .Rem do return false
	calls: for call in l.fn.calls {
		name := call.instance
		if name in l.caller_calls do continue
		if strings.has_prefix(name, "fn_math_") {
			for m in l.math do if m.name == name && m.caller do continue calls
			return false
		}
		// Bits and wrapping arithmetic can't fail.
		if strings.has_prefix(name, "fn_bits_") || strings.has_prefix(name, "fn_wrap_") do continue
		// Constructing an empty slot for a held result has no caller site.
		if part, ok := l.results[name]; ok && part.op == .None do continue
		// So has a read of a list where it's known to be in range, as a release build's loop makes.
		if list, ok := l.lists[name]; ok && (list.op == .Length || list.op == .PushNone || list.op == .Item || list.op == .AtKnown || list.op == .PutKnown ||
		   list.op == .Index && list.at == "") {
			continue
		}
		if strings.has_prefix(name, "fn_caller_") || strings.has_prefix(name, "fn_text_format_") ||
		   strings.has_prefix(name, "fn_format_") || strings.has_prefix(name, "fn_make_") ||
		   strings.has_prefix(name, "fn_ref_none_") || name == "fn_str_none" {
			continue
		}
		switch name {
		case "fn_text_char", "fn_text_float", "fn_text_uint", "fn_text_f32", "fn_text_compare", "fn_text_ne", "fn_bool_equal", "fn_ir_lab_print", LAB_COVER_ENTER:
		case: return false
		}
	}
	return true
}
