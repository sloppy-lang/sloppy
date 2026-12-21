package sloppy

import "core:strings"

// The same functions the ordinary C labels as keeping their caller's place.
lab_callers_place :: proc(f: ^Fn_Info) -> bool {
	if f == nil do return false
	if about_caller(f) do return true
	if f.library != "prelude" || f.decl == nil || f.decl.body == nil || f.owner == nil do return false
	return f.owner.name == "List" && f.name == "$item" || f.owner.name == "MutList" && f.name == "$item"
}

// A checked operation with a fixed source site cannot stand in for one
// that names a dynamic caller. Allow ordinary calls and known site-free
// imports here. A nested about-caller call explicitly restores sl_at.
// In a strict build the arithmetic is given the caller's place instead
// (`caller_checks`), and only what isn't is refused.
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
		if l.caller_checks && (strings.has_prefix(name, "fn_bits_") || strings.has_prefix(name, "fn_wrap_")) do continue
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

// Runtime locations are static C strings. Only the imports interpret
// their address; it stays a word in the current activation across calls.
lab_caller_bridge :: proc(out: ^strings.Builder, fn: Lab_Function, i: int) -> bool {
	name := fn.calls[i].instance
	switch name {
	case "fn_caller_save":
		strings.write_string(out, "return (int64_t)(uintptr_t)sl_where; }\n")
	case "fn_caller_restore":
		strings.write_string(out, "sl_where = (const char *)(uintptr_t)sl_a0; return 0; }\n")
	case "fn_caller_place":
		strings.write_string(out, "const char *at = (const char *)(uintptr_t)sl_a0; return sl_string_copy(at, (int64_t)strlen(at)); }\n")
	case "fn_caller_panic":
		strings.write_string(out, "sl_panic_string((const char *)(uintptr_t)sl_a1, sl_a0); return 0; }\n")
	case:
		if !strings.has_prefix(name, "fn_caller_site_") do return false
		lab_set_location(out, fn, i)
		strings.write_string(out, "return 0; }\n")
	}
	return true
}
