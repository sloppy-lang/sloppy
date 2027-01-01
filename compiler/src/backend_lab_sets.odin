package sloppy

import "core:slice"

// A closed set (e.g. http.Reply or Shape | int) travels in a held box
// like Result. The tagged C value itself is never a raw pointer.
lab_reply_set :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t == nil || t.kind != .Set || len(type_members(t)) < 2 || !lab_result_closed(t) do return false
	for m in type_members(t) {
		m := prune(m)
		simple := lab_simple_type(m) || lab_raw_pointer(m) || lab_interface(m) || lab_ref_option(m) || lab_held_option(m) || lab_option_type(m) || lab_result_type(m) ||
		          lab_number_type(m) || lab_decimal_type(m) || lab_string_wrapper(m) || lab_float_word(m) || lab_char_type(m) || lab_f32_type(m)
		if simple do continue
		if !lab_reference(lab_kind(m)) do return false
	}
	// Distinct variants can collapse to a single pointer in canon_in.
	return len(lab_result_members(t)) > 1
}

// Only an exact member may enter through the ordinary converter. Checking
// the member before looking up the C name rules out layout-only matches.
lab_set_coerce :: proc(l: ^Lab_Lowering, e: ^Expr, id: int, to: ^Type) -> (int, bool) {
	from := lab_body_type(l, e)
	kind := l.fn.code[id].kind
	if types_equal(from, to) do return id, kind == .Obj
	from_set := from.kind == .Set && to.kind == .Set && lab_reply_set(from) && lab_reply_set(to)
	if !from_set && lab_result_member(to, from) < 0 do return 0, false
	convert := lab_set_conversion(from, to)
	if lab_interface(from) {
		// The converter needs the pair inside the box. As with any
		// aggregate widening, lend it and retain the new active member.
		if kind != .Obj || convert == "" do return 0, false
		return lab_result_convert(l, e, id, to, .Widen), true
	}
	if from_set {
		// Widen one boxed closed set into another, moving its active owner.
		if kind != .Obj || convert == "" do return 0, false
		key, target := lab_record_key(from), lab_record_key(to)
		name := aprintf("fn_set_widen_%s_%s", key, target)
		l.results[name] = {op = .Set_Widen, type = to, from = from, convert = convert}
		append(&l.fn.calls, Lab_Call{instance = name, symbol = name, result = .Obj, no_unwind = true,
		                            params = slice.clone([]Lab_Kind{.Obj}), takes = slice.clone([]bool{true}),
		                            args = slice.clone([]int{id}), records = slice.clone([]string{target, key})})
		return lab_invoke(l, {op = .Call, kind = .Obj, a = len(l.fn.calls) - 1, line = int(e.pos.line)}), true
	}
	from_kind := lab_result_value_kind(from)
	if kind != from_kind || !lab_reference(kind) && !lab_simple_type(from) && !lab_raw_pointer(from) && !lab_number_type(from) && !lab_char_type(from) && !lab_float_word(from) do return 0, false
	return lab_box_conversion(l, e, id, to, convert)
}

// Evaluate a member expression, or an existing set, as its boxed closed set.
// Member scalars (including floats and nominal ints) use their own checked
// evaluator before the ordinary C converter boxes them.
lab_set_expr :: proc(l: ^Lab_Lowering, e: ^Expr, to: ^Type) -> (result: int, success: bool) {
	from := lab_body_type(l, e)
	if types_equal(from, to) {
		id, ok := lab_set_value(l, e)
		return id, ok && l.fn.code[id].kind == .Obj
	}
	id: int
	ok: bool
	if lab_f32_type(from) || lab_number_type(from) {
		id, ok = lab_number_value(l, e, from)
	} else if lab_float_type(from) || lab_float_word(from) {
		id, ok = lab_float_value(l, e)
	} else if lab_char_type(from) {
		id, ok = lab_char_value(l, e)
	} else if lab_option_type(from) {
		// An option of a word, as `int?` in `int? | int`, is a pair: whether it's there and what it holds, both passed to the converter.
		convert := lab_set_conversion(from, to)
		if lab_result_member(to, from) < 0 || convert == "" do return 0, false
		opt := lab_option(l, e) or_return
		name := aprintf("fn_set_pair_%s", convert)
		l.results[name] = {op = .Convert, type = to, convert = convert, from = from}
		return lab_text_call(l, e, {instance = name, result = .Obj, no_unwind = true, records = slice.clone([]string{lab_record_key(to), "", ""}),
		                            params = slice.clone([]Lab_Kind{.Bool, .I64}), takes = make([]bool, 2),
		                            args = slice.clone([]int{opt.present, opt.value})}), true
	} else {
		id, ok = lab_expr(l, e)
	}
	if !ok do return 0, false
	return lab_set_coerce(l, e, id, to)
}

lab_set_value :: proc(l: ^Lab_Lowering, e: ^Expr) -> (result: int, success: bool) {
	if made := lab_made(l, e); made != nil do return lab_set_value(l, made)
	if lab_handle_fallback(l, e) do return 0, false
	if v, ok := e.v.(If_Expr); ok do return lab_if_value(l, e, v, .Obj, result_type = lab_body_type(l, e))
	if v, ok := e.v.(Field_Expr); ok do return lab_option_field(l, e, v)
	if v, ok := e.v.(Match_Expr); ok do return lab_match_value(l, v, .Obj, result_type = lab_body_type(l, e))
	if v, ok := e.v.(Try_Expr); ok do return lab_result_try(l, v.value)
	if v, ok := e.v.(Index_Expr); ok && !v.optional do return lab_list_read(l, e, v.base, v.index)
	// `failure ?? Invalid { ... }`: the option's member as it is, or the default made one of the set, as an `if` arm is.
	if v, ok := e.v.(Binary); ok && v.op == .Coalesce do return lab_result_default(l, v, .Obj)
	#partial switch res in e.res {
	case Res_Const:
		id, _, ok := lab_held_const(l, e)
		return id, ok
	case Res_Local:
		if id, boxed := lab_box_read(l, e); boxed do return id, true
		b, t := res.binding, lab_body_type(l, e)
		if slot, found := l.list_slots[b]; found && types_equal(lab_binding_type(l, b), t) {
			return lab_list_index(l, slot.key, .Obj, t, slot.holder, slot.index, e.pos), true
		}
		id, found := l.locals[b]
		// A `var` of one is in a slot of its own (lab_local_ref).
		if found && b.is_var && !b.boxed && l.fn.code[id].op == .Slot && types_equal(lab_binding_type(l, b), t) {
			return lab_local_read(l, id, .Obj), true
		}
		return id, found && !b.boxed && !b.is_var && types_equal(lab_binding_type(l, b), t) && l.fn.code[id].kind == .Obj
	case Res_Value_Call:
		if v, call := e.v.(Call); call do return lab_indirect(l, e, v, res)
	case Res_Call:
		if lab_ir_expecting(l, res) do return lab_ir_expect(l, e, res)
		if res.receiver != nil && chain_is_optional(res.receiver) do return 0, false
		if res.f.owner != nil && res.f.owner.kind == .Interface {
			lab_ir_dispatch(l, e, res)
			if site, found := gf.fc.lab_dispatches[e]; found do return lab_dispatch_call(l, e, site)
		}
		op := lab_call(l, e, false) or_return
		return lab_invoke(l, op), true
	}
	return 0, false
}

// A set keeps its canonical C tag. Only read a member on its matching
// edge; the ordinary pattern cleanup then owns the extracted reference.
lab_set_read :: proc(l: ^Lab_Lowering, t: ^Type, box: int, pos: Pos, member := -1) -> int {
	key := lab_record_key(t)
	read := Lab_Call{instance = aprintf("fn_set_tag_%s", key), result = .I64, no_unwind = true,
	                 params = slice.clone([]Lab_Kind{.Obj}), takes = make([]bool, 1),
	                 records = slice.clone([]string{"", key}), args = slice.clone([]int{box})}
	if member >= 0 {
		item := lab_result_members(t)[member]
		read.instance, read.result = aprintf("fn_set_value_%s_%d", key, member), lab_result_value_kind(item)
		if read.result == .Obj do read.records[0] = lab_record_key(item)
	}
	l.results[read.instance] = {op = member < 0 ? .Set_Tag : .Set_Value, type = t, member = member}
	read.symbol = read.instance
	append(&l.fn.calls, read)
	// An option of a word, as `int?` in `int? | int`, is a pair, whose second value follows the call's: see lab_option_pair.
	return lab_invoke(l, {op = .Call, kind = read.result == .Optional ? .I64 : read.result, a = len(l.fn.calls) - 1, line = int(pos.line)})
}

// The same member selection applies inside Err, where the reader can
// project straight from the Result without boxing the intermediate set.
lab_pattern_member :: proc(l: ^Lab_Lowering, t: ^Type, p: ^Pattern) -> int {
	#partial switch v in p.v {
	case Pat_Typed:
		inst := gf.emitting
		target := subst(c.pattern_types[p], inst.from, inst.to)
		// A table conversion can match more than one tag.
		if target == nil || lab_interface(target) do return -1
		return lab_result_member(t, target)
	case Pat_Ctor:
		// Don't choose between instantiations of one generic declaration.
		at := -1
		for m, i in lab_result_members(t) {
			if m.info != v.info do continue
			if at >= 0 do return -1
			at = i
		}
		return at
	}
	return -1
}

// A common field of every member is read only from the selected variant.
lab_set_field :: proc(l: ^Lab_Lowering, e: ^Expr, field: Field_Expr, base: ^Type) -> (result: int, success: bool) {
	out := lab_body_type(l, e)
	t, set := out, base
	kind := lab_result_value_kind(out)
	if lab_set_option(base) {
		if !lab_ref_option(out) do return 0, false
		t, set, kind = out.args[0], base.args[0], .Obj
	}
	if kind == .Void || kind == .Optional do return 0, false
	members := lab_result_members(set)
	if len(members) == 0 do return 0, false
	for m in members {
		m := prune(m)
		if m.kind != .Named || m.info.kind != .Record do return 0, false
		found := false
		for f in m.info.fields {
			if f.name != field.name do continue
			if !types_equal(subst(f.type, m.info.params, m.args), t) do return 0, false
			found = true
			break
		}
		if !found do return 0, false
	}
	owner := lab_expr(l, field.base) or_return
	key := lab_record_key(base)
	name := aprintf("fn_set_field_%s_%s", key, lab_member(field.name))
	l.results[name] = {op = .Set_Field, type = base, field = field.name}
	call := Lab_Call{instance = name, symbol = name, result = kind, no_unwind = true,
	                 params = slice.clone([]Lab_Kind{.Obj}), takes = make([]bool, 1),
	                 records = slice.clone([]string{"", key}), args = slice.clone([]int{owner})}
	if kind == .Obj do call.records[0] = lab_record_key(out)
	append(&l.fn.calls, call)
	return lab_invoke(l, {op = .Call, kind = kind, a = len(l.fn.calls) - 1, line = int(e.pos.line)}), true
}

lab_set_pattern :: proc(l: ^Lab_Lowering, t: ^Type, box, tag: int, p: ^Pattern, base: int, final: bool) -> bool {
	members := lab_result_members(t)
	if !lab_reply_set(t) || len(members) != len(type_members(t)) do return false
	for m in type_members(t) do if lab_result_member(t, m) < 0 do return false
	at := lab_pattern_member(l, t, p)
	if at < 0 do return false
	if !final {
		actual := tag
		if actual < 0 do actual = lab_set_read(l, t, box, p.pos)
		lab_pattern_tag(l, actual, at, base)
	}
	if pat, typed := p.v.(Pat_Typed); typed && pat.name == "_" do return true
	item := members[at]
	item_kind := lab_result_value_kind(item)
	if !lab_reference(item_kind) && !lab_simple_type(item) && !lab_raw_pointer(item) && !lab_ref_option(item) && !lab_held_option(item) && !lab_option_type(item) && !lab_result_type(item) &&
	   !lab_number_type(item) && !lab_char_type(item) && !lab_float_type(item) && !lab_f32_type(item) && !lab_float_word(item) && !lab_interface(item) {
		return false
	}
	value := lab_set_read(l, t, box, p.pos, at)
	if _, typed := p.v.(Pat_Typed); typed do return lab_pattern_bind(l, c.bindings[p], item, value)
	return lab_pattern(l, item, value, p, base, final)
}
