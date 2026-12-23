package sloppy

import "core:slice"

// A captured `var` lives in a box that both the function and its closures
// retain. The ordinary generator already makes the box's C type, drop, share
// and trace rows; the IR treats the box as an opaque reference and calls
// these three adapters to read, replace and allocate it.
Lab_Box_Rep :: enum {Word, Float, RefOption, Option, Held}

Lab_Box :: struct {
	name, drop, key: string,
	type:            ^Type,
	ct:              ^C_Type,
	kind:            Lab_Kind,
	layout:          string,
	rep:             Lab_Box_Rep,
	root:            bool,
}

Lab_Box_Local :: struct {
	id:   int,
	meta: Lab_Box,
}

lab_box_meta :: proc(g: ^Gen, t: ^Type) -> (meta: Lab_Box, ok: bool) {
	if t == nil do return
	return lab_ir_box(g, t)
}

lab_box_value_direct :: proc(l: ^Lab_Lowering, e: ^Expr, meta: Lab_Box) -> (result: int, success: bool) {
	t := meta.type
	id: int
	ok: bool
	switch {
	case meta.rep == .RefOption:
		id, ok = lab_ref_value(l, e)
	case meta.rep == .Float:
		id, ok = lab_float_value(l, e)
	case lab_char_type(t):
		id, ok = lab_char_value(l, e)
	case lab_number_type(t) || lab_duration(t):
		id, ok = lab_number_value(l, e, t)
	case:
		id, ok = lab_expr(l, e)
	}
	if !ok || l.fn.code[id].kind != meta.kind do return 0, false
	return id, true
}

lab_box_value :: proc(l: ^Lab_Lowering, e: ^Expr, meta: Lab_Box) -> (result: int, success: bool) {
	if meta.rep == .Held {
		if local, ok := e.res.(Res_Local); ok && local.binding != nil && local.binding.boxed && local.binding in l.box_locals && types_equal(meta.type, lab_body_type(l, e)) {
			id, read := lab_box_get(l, e, local.binding)
			return id, read && l.fn.code[id].kind == .Obj
		}
		if lab_decimal_type(meta.type) do return lab_box_value_direct(l, e, meta)
		if lab_held_option(meta.type) do return lab_field_value(l, e)
		return lab_held_value(l, e, meta.type)
	}
	return lab_box_value_direct(l, e, meta)
}

// What's in a `var` that a closure captured, or that a defer reads, where `e` is one.
lab_box_read :: proc(l: ^Lab_Lowering, e: ^Expr) -> (result: int, found: bool) {
	local := e.res.(Res_Local) or_return
	b := local.binding
	if cell, deferred := l.defer_refs[b]; deferred do return lab_defer_ref_read(l, e, b, cell), true
	if b == nil || !b.boxed || b == l.cancel_out || b not_in l.box_locals do return 0, false
	return lab_box_get(l, e, b)
}

lab_defer_ref_read :: proc(l: ^Lab_Lowering, e: ^Expr, b: ^Binding, cell: int) -> int {
	kind, key := lab_defer_ref_layout(l, b)
	return lab_text_call(l, e, {instance = lab_defer_ref_instance("fn_defer_ref_get", key), result = kind, no_unwind = true,
	    params = slice.clone([]Lab_Kind{.Obj}), records = slice.clone([]string{key, lab_defer_key()}),
	    takes = make([]bool, 1), args = slice.clone([]int{cell})})
}

lab_box_new :: proc(l: ^Lab_Lowering, pos: Pos, meta: Lab_Box, value: int) -> int {
	name := aprintf("fn_box_new_%s", meta.name)
	takes := make([]bool, 1)
	takes[0] = lab_reference(meta.kind)
	value_layout := meta.kind == .Obj ? meta.layout : ""
	call := Lab_Call{
		instance = name, symbol = name, result = .Obj, no_unwind = true,
		params = slice.clone([]Lab_Kind{meta.kind}), takes = takes,
		records = slice.clone([]string{meta.key, value_layout}),
		args = slice.clone([]int{value}),
	}
	return lab_call_at(l, pos, call)
}

lab_box_get :: proc(l: ^Lab_Lowering, e: ^Expr, b: ^Binding) -> (result: int, success: bool) {
	local, found := l.box_locals[b]
	if !found do return 0, false
	meta := local.meta
	name := aprintf("fn_box_get_%s", meta.name)
	result_layout := meta.kind == .Obj ? meta.layout : ""
	call := Lab_Call{
		instance = name, symbol = name, result = meta.kind, no_unwind = true,
		params = slice.clone([]Lab_Kind{.Obj}), takes = make([]bool, 1),
		records = slice.clone([]string{result_layout, meta.key}),
		args = slice.clone([]int{local.id}),
	}
	return lab_call_at(l, e.pos, call), true
}

lab_box_set :: proc(l: ^Lab_Lowering, pos: Pos, local: Lab_Box_Local, value: int) -> int {
	meta := local.meta
	name := aprintf("fn_box_set_%s", meta.name)
	takes := make([]bool, 2)
	takes[1] = lab_reference(meta.kind)
	value_layout := meta.kind == .Obj ? meta.layout : ""
	call := Lab_Call{
		instance = name, symbol = name, result = .I64, no_unwind = !meta.ct.rc, // another lets go of what was there
		params = slice.clone([]Lab_Kind{.Obj, meta.kind}), takes = takes,
		records = slice.clone([]string{"", meta.key, value_layout}),
		args = slice.clone([]int{local.id, value}),
	}
	return lab_call_at(l, pos, call)
}

lab_box_new_option :: proc(l: ^Lab_Lowering, pos: Pos, meta: Lab_Box, opt: Lab_Option) -> int {
	name := aprintf("fn_box_new_%s", meta.name)
	call := Lab_Call{
		instance = name, symbol = name, result = .Obj, no_unwind = true,
		params = slice.clone([]Lab_Kind{.Bool, .I64}), takes = make([]bool, 2),
		records = slice.clone([]string{meta.key, "", ""}), args = slice.clone([]int{opt.present, opt.value}),
	}
	return lab_call_at(l, pos, call)
}

lab_box_get_option :: proc(l: ^Lab_Lowering, e: ^Expr, b: ^Binding) -> (result: Lab_Option, success: bool) {
	local, found := l.box_locals[b]
	if !found || local.meta.rep != .Option do return {}, false
	name := aprintf("fn_box_get_%s", local.meta.name)
	call := Lab_Call{
		instance = name, symbol = name, result = .Optional, no_unwind = true,
		params = slice.clone([]Lab_Kind{.Obj}), takes = make([]bool, 1),
		records = slice.clone([]string{"", local.meta.key}), args = slice.clone([]int{local.id}),
	}
	tag := lab_call_at(l, e.pos, call)
	return lab_option_pair(l, tag), true
}

lab_box_set_option :: proc(l: ^Lab_Lowering, pos: Pos, local: Lab_Box_Local, opt: Lab_Option) -> int {
	meta := local.meta
	name := aprintf("fn_box_set_%s", meta.name)
	call := Lab_Call{
		instance = name, symbol = name, result = .I64, no_unwind = true,
		params = slice.clone([]Lab_Kind{.Obj, .Bool, .I64}), takes = make([]bool, 3),
		records = slice.clone([]string{"", meta.key, "", ""}),
		args = slice.clone([]int{local.id, opt.present, opt.value}),
	}
	return lab_call_at(l, pos, call)
}

lab_let_boxed :: proc(l: ^Lab_Lowering, v: Let_Stmt, b: ^Binding) -> bool {
	if b == nil || !b.boxed || v.otherwise != nil || let_err_name(v) != "" do return false
	meta, ok := lab_box_meta(l.gen, lab_binding_type(l, b))
	if !ok do return false
	box: int
	if meta.rep == .Option {
		opt, valid := lab_option(l, v.value)
		if !valid do return false
		box = lab_box_new_option(l, v.value.pos, meta, opt)
	} else {
		value, valid := lab_box_value(l, v.value, meta)
		if !valid do return false
		box = lab_box_new(l, v.value.pos, meta, value)
	}
	lab_take(l, box)
	append(&l.owned, box)
	lab_end_expr(l)
	l.box_locals[b] = Lab_Box_Local{box, meta}
	return true
}

lab_box_assign :: proc(l: ^Lab_Lowering, v: Assign_Stmt, b: ^Binding) -> bool {
	local, found := l.box_locals[b]
	if !found do return false
	meta := local.meta
	if meta.rep == .Option {
		if v.op != .Set do return false
		opt, valid := lab_option(l, v.value)
		if !valid do return false
		lab_box_set_option(l, v.target.pos, local, opt)
		lab_end_expr(l)
		return true
	}
	if v.op != .Set {
		if meta.kind != .I64 && !lab_decimal_type(meta.type) do return false
		value: int
		valid: bool
		if meta.kind == .Obj do value, valid = lab_update_value(l, v, meta.type)
		else do value, valid = lab_box_value(l, v.value, meta)
		if !valid do return false
		old, read := lab_box_get(l, v.target, b)
		if !read do return false
		if !types_equal(meta.type, t_int) || v.op != .Add && v.op != .Sub && v.op != .Mul {
			value, valid = lab_updated(l, v, meta.type, old, value)
			if !valid do return false
			lab_box_set(l, v.target.pos, local, value)
			lab_end_expr(l)
			return true
		}
		op: Binary_Op
		#partial switch v.op {
		case .Add: op = .Add
		case .Sub: op = .Sub
		case .Mul: op = .Mul
		case:
			return false
		}
		value = lab_checked_sum(l, op, old, value, v.target.pos)
		lab_box_set(l, v.target.pos, local, value)
		lab_end_expr(l)
		return true
	}
	if meta.rep == .Word && meta.kind == .Obj {
		if e, field := lab_update_receiver(v); e != nil && field == "" && lab_moves_receiver(l, e, meta.type) {
			return lab_box_update(l, v, local, e)
		}
	}
	value, valid := lab_box_value(l, v.value, meta)
	if !valid do return false
	lab_box_set(l, v.target.pos, local, value)
	lab_end_expr(l)
	return true
}

// `seen = seen.add(n)` on a `var` a closure captured, as lab_exchange_update does it for a
// field: the box lets go of what was read from it once the arguments are worked out, so the call changes it in place.
lab_box_update :: proc(l: ^Lab_Lowering, v: Assign_Stmt, local: Lab_Box_Local, e: ^Expr) -> bool {
	meta := local.meta
	res := e.res.(Res_Call)
	b := v.target.res.(Res_Local).binding
	receiver := lab_box_get(l, res.receiver, b) or_return
	op := lab_call(l, e, false, moving_self = true) or_return
	if op.kind != .Obj || l.fn.calls[op.a].records[0] != meta.layout || l.fn.code[receiver].kind != .Obj do return false
	name := aprintf("fn_box_off_%s", meta.name)
	lab_call_at(l, v.target.pos, {
		instance = name, symbol = name, result = .I64, no_unwind = true,
		params = slice.clone([]Lab_Kind{.Obj, .Obj}), takes = make([]bool, 2),
		records = slice.clone([]string{"", meta.key, meta.layout}), args = slice.clone([]int{local.id, receiver}),
	})
	l.fn.calls[op.a].args[0] = receiver
	value := lab_invoke(l, op)
	lab_box_set(l, v.target.pos, local, value)
	lab_end_expr(l)
	return true
}
