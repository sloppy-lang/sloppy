package sloppy

import "core:slice"
import "core:strings"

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
	if g.ir_only != nil do return lab_ir_box(g, t)
	t := prune(t)
	if lab_f32_type(t) || lab_decimal_type(t) do return

	rep := Lab_Box_Rep.Word
	kind: Lab_Kind
	layout: string
	ref_option := lab_ref_option(t)
	option := lab_option_type(t) && !ref_option
	switch {
	case option:
		kind, rep = .Optional, .Option
	case ref_option:
		kind, layout, rep = .Obj, lab_record_key(t), .RefOption
	case lab_held_option(t):
		kind, layout, rep = .Obj, lab_record_key(t), .Held
	case lab_float_type(t):
		kind, rep = .I64, .Float
	case lab_char_type(t):
		kind = .I64
	case lab_number_type(t) || lab_duration(t):
		kind = .I64
	case lab_closure_type(t):
		if !lab_result_closed(t) do return
		kind, layout = .Obj, lab_record_key(t)
	case:
		k := lab_kind(t)
		if k != .I64 && k != .Bool && k != .Str && k != .Obj do return
		kind = k
		if k == .Obj do layout = lab_record_key(t)
	}
	name, drop, root, ct := lab_box_details(t)
	if ct == nil do return
	if !ref_option && rep != .Held && kind == .Obj && !ct.heap do return
	if kind == .Str && !ct.heap do return
	key := lab_layout_id(lab_stable_id(tprintf("lab box %s", name)))
	meta = Lab_Box{
		name = name, drop = drop, key = key, type = t, ct = ct,
		kind = kind, layout = layout, rep = rep, root = root,
	}
	return meta, true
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
		if local, ok := e.res.(Res_Local); ok && local.binding != nil && local.binding.boxed && local.binding in l.box_locals {
			id, read := lab_box_get(l, e, local.binding)
			return id, read && l.fn.code[id].kind == .Obj
		}
		if lab_decimal_type(meta.type) do return lab_box_value_direct(l, e, meta)
		return lab_field_value(l, e)
	}
	return lab_box_value_direct(l, e, meta)
}

lab_box_new :: proc(l: ^Lab_Lowering, pos: Pos, meta: Lab_Box, value: int) -> int {
	name := aprintf("fn_box_new_%s", meta.name)
	takes := make([]bool, 1)
	takes[0] = lab_reference(meta.kind)
	value_layout := meta.kind == .Obj ? meta.layout : ""
	call := Lab_Call{
		instance = name, symbol = name, result = .Obj,
		params = slice.clone([]Lab_Kind{meta.kind}), takes = takes,
		records = slice.clone([]string{meta.key, value_layout}),
		args = slice.clone([]int{value}),
	}
	return lab_call_at(l, pos, call)
}

lab_box_get :: proc(l: ^Lab_Lowering, e: ^Expr, b: ^Binding) -> (result: int, success: bool) {
	local, found := l.box_locals[b]
	if !found || l.early do return 0, false
	meta := local.meta
	name := aprintf("fn_box_get_%s", meta.name)
	result_layout := meta.kind == .Obj ? meta.layout : ""
	call := Lab_Call{
		instance = name, symbol = name, result = meta.kind,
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
		instance = name, symbol = name, result = .I64,
		params = slice.clone([]Lab_Kind{.Obj, meta.kind}), takes = takes,
		records = slice.clone([]string{"", meta.key, value_layout}),
		args = slice.clone([]int{local.id, value}),
	}
	return lab_call_at(l, pos, call)
}

lab_box_new_option :: proc(l: ^Lab_Lowering, pos: Pos, meta: Lab_Box, opt: Lab_Option) -> int {
	name := aprintf("fn_box_new_%s", meta.name)
	call := Lab_Call{
		instance = name, symbol = name, result = .Obj,
		params = slice.clone([]Lab_Kind{.Bool, .I64}), takes = make([]bool, 2),
		records = slice.clone([]string{meta.key, "", ""}), args = slice.clone([]int{opt.present, opt.value}),
	}
	return lab_call_at(l, pos, call)
}

lab_box_get_option :: proc(l: ^Lab_Lowering, e: ^Expr, b: ^Binding) -> (result: Lab_Option, success: bool) {
	local, found := l.box_locals[b]
	if !found || l.early || local.meta.rep != .Option do return {}, false
	name := aprintf("fn_box_get_%s", local.meta.name)
	call := Lab_Call{
		instance = name, symbol = name, result = .Optional,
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
		instance = name, symbol = name, result = .I64,
		params = slice.clone([]Lab_Kind{.Obj, .Bool, .I64}), takes = make([]bool, 3),
		records = slice.clone([]string{"", meta.key, "", ""}),
		args = slice.clone([]int{local.id, opt.present, opt.value}),
	}
	return lab_call_at(l, pos, call)
}

lab_let_boxed :: proc(l: ^Lab_Lowering, v: Let_Stmt, b: ^Binding) -> bool {
	if l.early || b == nil || !b.boxed || v.otherwise != nil || let_err_name(v) != "" do return false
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
	l.box_sites[meta.name] = meta
	return true
}

lab_box_assign :: proc(l: ^Lab_Lowering, v: Assign_Stmt, b: ^Binding) -> bool {
	local, found := l.box_locals[b]
	if !found || l.early do return false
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
		if meta.kind != .I64 && (l.gen.ir_only == nil || !lab_decimal_type(meta.type)) do return false
		value: int
		valid: bool
		if meta.kind == .Obj do value, valid = lab_update_value(l, v, meta.type)
		else do value, valid = lab_box_value(l, v.value, meta)
		if !valid do return false
		old, read := lab_box_get(l, v.target, b)
		if !read do return false
		if l.gen.ir_only != nil && (!types_equal(meta.type, t_int) || v.op != .Add && v.op != .Sub && v.op != .Mul) {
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

// `seen = seen.add(n)` on a `var` a closure captured, as stock's `replaces_receiver` has it and lab_exchange_update does for a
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
		instance = name, symbol = name, result = .I64,
		params = slice.clone([]Lab_Kind{.Obj, .Obj}), takes = make([]bool, 2),
		records = slice.clone([]string{"", meta.key, meta.layout}), args = slice.clone([]int{local.id, receiver}),
	})
	l.fn.calls[op.a].args[0] = receiver
	value := lab_invoke(l, op)
	lab_box_set(l, v.target.pos, local, value)
	lab_end_expr(l)
	return true
}

lab_box_bridge :: proc(g: ^Gen, out: ^strings.Builder, name: string, call: Lab_Call) -> bool {
	op, field: string
	switch {
	case strings.has_prefix(name, "fn_box_new_"):
		op, field = "new", strings.trim_prefix(name, "fn_box_new_")
	case strings.has_prefix(name, "fn_box_get_"):
		op, field = "get", strings.trim_prefix(name, "fn_box_get_")
	case strings.has_prefix(name, "fn_box_set_"):
		op, field = "set", strings.trim_prefix(name, "fn_box_set_")
	case strings.has_prefix(name, "fn_box_off_"):
		op, field = "off", strings.trim_prefix(name, "fn_box_off_")
	case:
		return false
	}
	meta, ok := g.lab_boxes[field]
	if !ok do return false
	box := meta.name
	switch op {
	case "new":
		alloc := tprintf("sl_alloc(sizeof(%s), %s)", box, meta.drop)
		if meta.root do alloc = tprintf("sl_cycle_root(%s)", alloc)
		sbprintf(out, "%s *b = %s; ", box, alloc)
		switch meta.rep {
		case .Option:
			payload := lab_box_ctype(meta.type.args[0])
			sbprintf(out, "b->v = (%s){{.tag = sl_a0 ? 0 : 1}}; if (sl_a0) b->v.as.v_f_Some.sl_p0 = (%s)sl_a1; return b; }}\n", meta.ct.name, payload.name)
		case .Float:
			strings.write_string(out, "memcpy(&b->v, &sl_a0, sizeof b->v); return b; }\n")
		case .RefOption:
			inner := lab_box_ctype(meta.type.args[0])
			sbprintf(out, "b->v = (%s){{.tag = sl_a0 == NULL}}; if (sl_a0) b->v.as.v_f_Some.sl_p0 = (%s)sl_a0; return b; }\n", meta.ct.name, inner.name)
		case .Held:
			inner := lab_result_box(meta.type)
			sbprintf(out, "%s *a = (%s *)sl_a0; b->v = a->v; ", inner.held, inner.held)
			if inner.rc do sbprintf(out, "%s ", lab_box_retain(meta.ct, "b->v"))
			strings.write_string(out, "sl_release(a); return b; }\n")
		case .Word:
			sbprintf(out, "b->v = (%s)sl_a0; return b; }\n", meta.ct.name)
		}
	case "get":
		sbprintf(out, "%s *b = (%s *)sl_a0; ", box, box)
		switch meta.rep {
		case .Option:
			strings.write_string(out, "return (LabOptional){b->v.tag, b->v.tag == 0 ? (int64_t)b->v.as.v_f_Some.sl_p0 : 0}; }\n")
		case .Float:
			strings.write_string(out, "int64_t bits; memcpy(&bits, &b->v, sizeof bits); return bits; }\n")
		case .RefOption:
			inner := lab_box_ctype(meta.type.args[0])
			sbprintf(out, "%s v = NULL; if (!b->v.tag) {{ v = b->v.as.v_f_Some.sl_p0; %s }} return v; }}\n", inner.name, lab_box_retain(inner, "v"))
		case .Held:
			inner := lab_result_box(meta.type)
			sbprintf(out, "%s *r = sl_alloc(sizeof(*r), %s); r->v = b->v; ", inner.held, inner.rc ? inner.held_drop : "NULL")
			if inner.rc do sbprintf(out, "%s ", lab_box_retain(meta.ct, "r->v"))
			strings.write_string(out, "return r; }\n")
		case .Word:
			if lab_reference(meta.kind) {
				sbprintf(out, "%s v = b->v; %s return v; }\n", meta.ct.name, lab_box_retain(meta.ct, "v"))
			} else {
				sbprintf(out, "return (%s)b->v; }\n", lab_c_type(meta.kind))
			}
		}
	case "off":
		sbprintf(out, "%s *b = (%s *)sl_a0; if ((void *)b->v == (void *)sl_a1) {{ b->v = NULL; sl_release(sl_a1); }} return 0; }}\n", box, box)
	case "set":
		sbprintf(out, "%s *b = (%s *)sl_a0; ", box, box)
		switch meta.rep {
		case .Option:
			payload := lab_box_ctype(meta.type.args[0])
			sbprintf(out, "b->v = (%s){{.tag = sl_a1 ? 0 : 1}}; if (sl_a1) b->v.as.v_f_Some.sl_p0 = (%s)sl_a2; return 0; }}\n", meta.ct.name, payload.name)
		case .Float:
			strings.write_string(out, "memcpy(&b->v, &sl_a1, sizeof b->v); return 0; }\n")
		case .RefOption:
			inner := lab_box_ctype(meta.type.args[0])
			sbprintf(out, "%s old = NULL; if (!b->v.tag) old = b->v.as.v_f_Some.sl_p0; b->v.tag = sl_a1 == NULL; if (sl_a1) b->v.as.v_f_Some.sl_p0 = (%s)sl_a1; %s return 0; }\n",
			         inner.name, inner.name, lab_box_release(inner, "old"))
		case .Held:
			inner := lab_result_box(meta.type)
			sbprintf(out, "%s *a = (%s *)sl_a1; %s old = b->v; b->v = a->v; ", inner.held, inner.held, meta.ct.name)
			if inner.rc do sbprintf(out, "%s ", lab_box_retain(meta.ct, "b->v"))
			sbprintf(out, "%s sl_release(a); return 0; }\n", lab_box_release(meta.ct, "old"))
		case .Word:
			if lab_reference(meta.kind) {
				sbprintf(out, "%s old = b->v; b->v = (%s)sl_a1; %s return 0; }\n", meta.ct.name, meta.ct.name, lab_box_release(meta.ct, "old"))
			} else {
				sbprintf(out, "b->v = (%s)sl_a1; return 0; }\n", meta.ct.name)
			}
		}
	}
	return true
}
