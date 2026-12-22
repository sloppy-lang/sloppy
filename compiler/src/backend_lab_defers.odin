package sloppy

import "core:slice"
import "core:strings"

Lab_Defer_Option :: struct {
	present, value: int, // cells holding the tag and word payload
}

// The cell owns the current value. All paths must see the same cell,
// including when only one arm registers a cleanup, so make it at the let.
lab_defer_cell :: proc(l: ^Lab_Lowering, b: ^Binding, e: ^Expr, id: int) -> bool {
	kind := l.fn.code[id].kind
	name, key: string
	cells: ^map[^Binding]int
	#partial switch kind {
	case .I64: name, cells = "fn_defer_i64", &l.defer_ints
	case .Bool: name, cells = "fn_sql_flag", &l.defer_bools
	case .Str: name, cells = "fn_defer_ref", &l.defer_refs
	case .Obj:
		t := lab_binding_type(l, b)
		if l.gen.ir_only == nil || !lab_ref_option(t) && !lab_deferred_ref(l, t) do return false
		name, cells, key = "fn_defer_ref", &l.defer_refs, lab_record_key(t)
	case: return false
	}
	cell := lab_text_call(l, e, {instance = name == "fn_defer_ref" ? lab_defer_ref_instance(name, key) : name, result = .Obj,
	    params = slice.clone([]Lab_Kind{kind}), records = slice.clone([]string{lab_defer_key(), key}),
	    takes = slice.clone([]bool{lab_reference(kind)}), args = slice.clone([]int{id})})
	lab_take(l, cell)
	append(&l.owned, cell)
	cells^[b] = cell
	return true
}

// A `var` that a defer reads and that's an object here, as a list, a record or a decimal in its box, which its cell has a reference to. A
// connection and the like moves from one owner to the next and is never in two places.
lab_deferred_ref :: proc(l: ^Lab_Lowering, t: ^Type) -> bool {
	if lab_program_handle(l, t) do return true
	if lab_db_handle(t) || lab_movable_owner(t) || lab_closure_type(t) do return false
	return lab_kind(t) == .Obj || lab_decimal_type(t) || lab_result_type(t) || lab_reply_set(t)
}

// A nullable reference has a layout key even when its cell is empty.
// A cell's helpers are named for what it holds, as the verifier takes a helper's name to have one signature in the whole program, and a cell
// of one record type and a cell of another differ in their records: `fn_defer_ref_get__T123`. A string's has no record and keeps the plain name.
lab_defer_ref_instance :: proc(base, key: string) -> string {return key == "" ? base : aprintf("%s__%s", base, key)}

// The helper a cell's name is for, without what it holds.
lab_defer_ref_base :: proc(name: string) -> string {
	if !strings.has_prefix(name, "fn_defer_ref") do return name
	if at := strings.index(name, "__"); at >= 0 do return name[:at]
	return name
}

lab_defer_ref_layout :: proc(l: ^Lab_Lowering, b: ^Binding) -> (kind: Lab_Kind, key: string) {
	t := lab_binding_type(l, b)
	if l.gen.ir_only != nil && lab_kind(t) == .Str do return .Str, ""
	return .Obj, lab_record_key(t)
}

// A cleanup borrows each cell once. Bind it as a cell, never as the
// value, so even two cleanups that update the same variable see each
// other's changes. Named numbers are immutable words here.
lab_ir_defer_capture :: proc(l, cleanup: ^Lab_Lowering, b: ^Binding, args: ^[dynamic]int, keys: ^[dynamic]string) -> bool {
	if b.boxed do return false
	if opt, found := l.defer_options[b]; found {
		if _, done := cleanup.defer_options[b]; done do return true
		if len(args^) + 2 > LAB_MAX_ENTRY do return false
		append(args, opt.present)
		append(keys, lab_defer_key())
		present := lab_argument(cleanup, .Obj, false)
		append(args, opt.value)
		append(keys, lab_defer_key())
		value := lab_argument(cleanup, .Obj, false)
		cleanup.defer_options[b] = {present, value}
		return true
	}
	kind, key := Lab_Kind.Obj, lab_defer_key()
	id: int
	target: ^map[^Binding]int
	switch {
	case b in l.defer_ints: id, target = l.defer_ints[b], &cleanup.defer_ints
	case b in l.defer_bools: id, target = l.defer_bools[b], &cleanup.defer_bools
	case b in l.defer_refs: id, target = l.defer_refs[b], &cleanup.defer_refs
	case b in l.numbers:
		if b.is_var do return false
		id, target = l.numbers[b], &cleanup.numbers
		kind, key = .I64, ""
	case b in l.floats:
		if b.is_var do return false
		id, target = l.floats[b], &cleanup.floats
		kind, key = .I64, ""
	case b in l.chars:
		if b.is_var do return false
		id, target = l.chars[b], &cleanup.chars
		kind, key = .I64, ""
	case:
		// A binding declared inside the cleanup is lowered there. Never
		// turn an outer mutable slot into a snapshot of its initial value.
		return b not_in l.locals && b not_in l.options && b not_in l.floats && b not_in l.chars
	}
	if b in target^ do return true
	if len(args^) >= LAB_MAX_ENTRY do return false
	append(args, id)
	append(keys, key)
	target^[b] = lab_argument(cleanup, kind, false)
	return true
}
