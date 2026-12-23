package sloppy

import "core:slice"

// The C value is a pair, not just the self pointer. Keep both words in
// one counted box. None is a null box; the two IR types still have distinct
// layout keys. Neither belongs in lab_kind (e.g. list and closure ABIs).
lab_interface :: proc(t: ^Type) -> bool {
	return t != nil && held_as_interface(t) && lab_result_closed(t)
}

lab_interface_option :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t != nil && t.kind == .Named && t.info == option_info && len(t.args) == 1 && lab_interface(t.args[0])
}

// Only use this at boundaries with explicit boxing for interface values.
// lab_ref_option alone promises a pointer in the payload.
lab_nullable :: proc(t: ^Type) -> bool {
	return lab_ref_option(t) || lab_interface_option(t)
}

// A nullable interface can move its box; plain interfaces follow the same
// borrowed aggregate convention as Results, including at lent entries.
lab_interface_param :: proc(inst: ^Instance, i: int) -> bool {
	return lab_interface_option(inst.params[i]) && !(i == 0 && inst.f.has_self && (inst.f.owner != option_info || lab_option_tag_self(inst)))
}

// Only an interface destination may box scalar operands with no lab_kind.
lab_maybe_interface :: proc(l: ^Lab_Lowering, e: ^Expr, to: ^Type) -> (result: int, success: bool) {
	if !lab_interface(to) do return lab_expr(l, e)
	actual := lab_body_type(l, e)
	defer if !success && l.gap != nil && l.gap.reason == "" {
		l.gap.pos, l.gap.reason = e.pos, "interface"
		l.gap.detail = aprintf("%s from %s", type_name(to), type_name(actual))
	}
	id: int
	if lab_number_type(actual) {
		id = lab_number_value(l, e, actual) or_return
	} else if lab_char_type(actual) {
		id = lab_char_value(l, e) or_return
	} else if lab_float_word(actual) {
		id = lab_float_value(l, e) or_return
	} else do id = lab_expr(l, e) or_return
	return lab_interface_coerce(l, e, id, to)
}

// A conversion consumes the concrete value and gives a scalar
// its fresh identity box. Onward calls and returns keep the pair, even
// when a method changed the table.
lab_interface_coerce :: proc(l: ^Lab_Lowering, e: ^Expr, id: int, to: ^Type) -> (int, bool) {
	if !lab_interface(to) do return 0, false
	from := lab_body_type(l, e)
	kind := l.fn.code[id].kind
	if types_equal(from, to) do return id, kind == .Obj
	want := lab_kind(from)
	if lab_number_type(from) || lab_char_type(from) || lab_float_word(from) do want = .I64
	else if lab_result_inner(from) do want = .Obj
	if !lab_result_closed(from) || lab_interface(from) || lab_db_handle(from) || kind != want || kind == .Optional || kind == .Void {
		return 0, false
	}
	conv := lab_interface_conversion(from, to)
	if conv == "" do return 0, false
	return lab_box_conversion(l, e, id, to, conv)
}

// A call selects either a typed vtable entry or the generic dispatcher
// for all type arguments, even those that don't occur in the signature.
Lab_Dispatch :: struct {
	name: string, // generic dispatcher, otherwise use the typed slot
	slot: int,
	iface: ^Type,
	params: []^Type,
	ret: ^Type,
	result_ret: ^Type,
	ask: Lab_Interface_Match,
}

// A concrete hit needs only its usual conversion. Otherwise use the table
// lookup or converter selected for each possible hit in canonical tag order.
Lab_Interface_Match :: struct {
	target: ^Type,
	cases: [dynamic]Lab_Interface_Case,
}

Lab_Interface_Case :: struct {
	member: int, // -1 for a pair, otherwise the active member of a set
	name: string,
	lookup: bool,
}

// A miss drops only this attempt (and earlier clauses of an if let).
// The match subject is owned outside base, so later arms can try again.
lab_interface_pattern :: proc(l: ^Lab_Lowering, from: ^Type, p: ^Pattern, subject, base: int, final: bool) -> bool {
	match := gf.fc.lab_matches[p]
	if match.target == nil || subject < 0 do return false
	// A nested payload has no expression of its own. The conversion needs
	// only its concrete source type and the position of the question.
	e := Expr{type = from, pos = p.pos}
	box: int
	if len(match.cases) == 0 && from.kind != .Set {
		ok: bool
		box, ok = lab_interface_coerce(l, &e, subject, match.target)
		if !ok do return false
		if !final do lab_clause_test(l, base, lab_add(l, {op = .Const, kind = .Bool, value = 1}), true)
	} else {
		if !lab_interface(from) && !lab_reply_set(from) do return false
		key, target := lab_record_key(from), lab_record_key(match.target)
		name := aprintf("fn_as_%s_%s", key, target)
		l.dispatches[name] = {iface = from, ask = match}
		box = lab_text_call(l, &e, {instance = name, result = .Obj, no_unwind = true, records = slice.clone([]string{target, key}),
		                            params = slice.clone([]Lab_Kind{.Obj}), takes = make([]bool, 1), args = slice.clone([]int{subject})})
		if !final do lab_clause_test(l, base, lab_ref_read(l, match.target, box, p.pos, true), true)
	}
	return p.v.(Pat_Typed).name == "_" || lab_pattern_bind(l, c.bindings[p], match.target, box)
}

lab_interface_value :: proc(l: ^Lab_Lowering, e: ^Expr) -> (result: int, success: bool) {
	if made := lab_made(l, e); made != nil do return lab_interface_value(l, made)
	t := lab_body_type(l, e)
	#partial switch v in e.v {
	case If_Expr: return lab_if_value(l, e, v, .Obj, result_type = t)
	case Field_Expr: return lab_option_field(l, e, v)
	case Match_Expr: return lab_match_value(l, v, .Obj, result_type = t)
	case Try_Expr: return lab_result_try(l, v.value)
	case Index_Expr:
		if v.optional do return 0, false
		return lab_list_read(l, e, v.base, v.index)
	case Call:
		if res, ok := e.res.(Res_Value_Call); ok do return lab_indirect(l, e, v, res)
	}
	if id, named, made := lab_held_const(l, e); named do return id, made
	if local, ok := e.res.(Res_Local); ok {
		if id, boxed := lab_box_read(l, e); boxed do return id, true
		b := local.binding
		if slot, found := l.list_slots[b]; found && types_equal(lab_binding_type(l, b), t) {
			// An immutable list stores the pair inline. A matched value
			// can outlive this iteration, or even the list itself.
			return lab_list_index(l, slot.key, .Obj, t, slot.holder, slot.index, e.pos), true
		}
		id, found := l.locals[b]
		if found && b.is_var && !b.boxed && l.fn.code[id].op == .Slot && types_equal(lab_binding_type(l, b), t) do return lab_local_read(l, id, .Obj), true
		return id, found && !b.is_var && !b.boxed && types_equal(lab_binding_type(l, b), t) && l.fn.code[id].kind == .Obj
	}
	res, ok := e.res.(Res_Call)
	if ok && e in gf.fc.lab_calls {
		if res.receiver != nil && chain_is_optional(res.receiver) do return 0, false
		op := lab_call(l, e, false) or_return
		return lab_invoke(l, op), true
	}
	return 0, false
}

lab_dispatch_call :: proc(l: ^Lab_Lowering, e: ^Expr, site: Lab_Dispatch) -> (result: int, success: bool) {
	res, ok := e.res.(Res_Call)
	if ok && res.receiver == nil {
		res = lab_ir_codec_method(res, site.iface)
		if res == nil do return 0, false
	}
	if !ok || res.receiver == nil || len(res.slots) != len(site.params) {
		return 0, false
	}
	base, t := lab_call_type(lab_body_type(l, res.receiver)), lab_call_type(lab_body_type(l, e))
	if lab_interface_option(base) && chain_is_optional(e) {
		if !lab_nullable(t) && !lab_held_option(t) && t.kind != .Void do return 0, false
		opt := lab_lifted_call(l, e, res, site) or_return
		return opt.value, true
	}
	want := site.result_ret != nil ? site.result_ret : site.ret
	if chain_is_optional(res.receiver) || !types_equal(want, t) || !types_equal(site.iface, base) do return 0, false
	self := lab_expr(l, res.receiver) or_return
	return lab_dispatch_present(l, e, res, site, self)
}

lab_dispatch_present :: proc(l: ^Lab_Lowering, e: ^Expr, res: Res_Call, site: Lab_Dispatch, self: int) -> (result: int, success: bool) {
	n := 1 + lab_arity(site.params)
	if n > LAB_MAX_ENTRY do return 0, false
	kind := lab_kind(site.ret)
	if lab_interface(site.ret) || lab_result_type(site.ret) || lab_reply_set(site.ret) || lab_boxed_number(site.ret) || lab_held_option(site.ret) || lab_held_wrapper(site.ret) {
		kind = .Obj
	} else if lab_nullable(site.ret) || lab_closure_type(site.ret) {
		kind = .Obj
	} else if site.ret.kind == .Void || lab_word_number(site.ret) {
		kind = .I64
	} else if !lab_instance_type(site.ret) && !lab_option_type(site.ret) {
		return 0, false
	}
	name: string
	if site.name != "" {
		// Generic dispatch checks for a table before evaluating arguments.
		name = aprintf("fn_dispatch_%s", site.name)
		made := aprintf("%s_made", name)
		l.dispatches[made] = site
		lab_text_call(l, e, {instance = made, result = .I64})
	}
	call := Lab_Call{result = kind, records = make([]string, n + 1),
	                 params = make([]Lab_Kind, n), args = make([]int, n), takes = make([]bool, n)}
	if kind == .Obj do call.records[0] = lab_record_key(site.ret)
	call.records[1] = lab_record_key(site.iface)
	call.params[0], call.args[0] = .Obj, self
	at := 1
	for slot, i in res.slots {
		p := site.params[i]
		if slot == nil do return 0, false
		if lab_interface(p) || (lab_reply_set(p) || lab_result_abi(p)) && !types_equal(p, lab_body_type(l, slot)) {
			// The thunk consumes a copy of the pair, not the IR box.
			call.params[at], call.records[at+1] = .Obj, lab_record_key(p)
			call.args[at] = lab_held_value(l, slot, p) or_return
			at += 1
			continue
		}
		if !lab_callback_value(p) && !lab_union(p) && !lab_float_word(p) do return 0, false
		actual := lab_call_type(lab_body_type(l, slot))
		// `PathForm.Accessor` for a `PathForm` is a variant of it, which is the same value.
		if !types_equal(p, actual) && !((lab_union(p) || lab_enum(p)) && lab_same_object(p, actual)) do return 0, false
		offset := res.f != nil && res.f.has_self ? 1 : 0
		borrowed := res.f != nil && param_borrowed(res.f, i + offset)
		lent := borrowed && lab_moves(l, slot)
		if lent do lab_lend(l, slot)
		working: bool
		at, working = lab_taken_argument(l, &call, at, p, slot, borrowed)
		if lent do lab_lent_end(l, slot)
		if !working do return 0, false
	}
	// An argument can itself dispatch with a different prototype.
	if name == "" do name = aprintf("fn_vtable_%s_%d", gf.fc.name, len(l.fn.calls))
	call.instance = name
	l.dispatches[name] = site
	id := lab_call_at(l, e.pos, call)
	target := site.result_ret != nil ? site.result_ret : site.ret
	if !types_equal(site.ret, target) {
		converted: int
		working: bool
		if lab_closure_type(site.ret) && lab_closure_type(target) {
			converted, working = lab_closure_convert(l, e, id, site.ret, target)
		} else if lab_reply_set(target) {
			converted, working = lab_box_conversion(l, e, id, target, lab_set_conversion(site.ret, target), site.ret)
		} else do working = false
		if !working do return 0, false
		id = converted
	}
	return id, true
}
