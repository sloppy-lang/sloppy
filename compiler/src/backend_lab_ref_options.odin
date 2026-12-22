package sloppy

import "core:slice"
import "core:strings"

// Only non-null heap values may use NULL for None. Keep the option out of
// lab_kind: an ordinary projection must never mistake it for the payload.
lab_ref_option :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t == nil || t.kind != .Named || t.info != option_info || len(t.args) != 1 do return false
	item := prune(t.args[0])
	// Only the prelude has $Erased? and it holds a nullable frame.
	if lab_erased(item) do return true
	if lab_pool_option(t) || lab_pool_held(item) || lab_log_held(item) do return true
	kind := lab_kind(item)
	if kind == .Str do return true
	// The closure is one non-null reference to its entry and environment.
	// Check the precise signature again before extracting or invoking it.
	if lab_closure_type(item) do return true
	// A case of an enum held as an object, as `Some(Mode.InCell)` is, is the enum's option, as a case of a union is the union's.
	if item.kind == .Variant do return lab_union(item) || kind == .Obj && lab_enum(item)
	if item.kind != .Named || kind != .Obj do return false
	return lab_bytes(item) || lab_mut_bytes(item) || lab_union(item) || lab_enum(item) || lab_list_item(item) != .Void || is_list(item.info) || lab_table(item) || lab_mutlist(item) || lab_json_out(item) ||
	       lab_task_handle(item) || lab_channel(item) || lab_atom(item) || lab_weak(item) || lab_extern_handle(item) || lab_db_handle(item) ||
	       lab_decoding_record(item) || lab_heap_record(item) && (ir_only_build || c_struct_of(item) == nil) || lab_heap_wrapper(item)
}

// A distinct, non-opaque one-value type around a nullable option, as
// `binary.Buffer(MutBytes?)`. It travels in the option's nullable form.
lab_wrapped_option :: proc(t: ^Type) -> ^Type {
	t := prune(t)
	if t == nil || t.kind != .Named || t.info.kind != .Distinct || t.info.is_opaque || t.info.is_prelude ||
	   len(t.args) != 0 || len(t.info.params) != 0 || t.info.type_decl == nil || t.info.type_decl.rule != nil ||
	   t.info.literal_checker != nil || t.info.base == nil {
		return nil
	}
	for c in t.info.conforms {
		p := prune(c)
		if p.kind == .Named && p.info != nil && (p.info == marshal_info || p.info.asks_marshal) do return nil
	}
	base := prune(t.info.base)
	if base.kind != .Named || base.info != option_info || len(base.args) != 1 do return nil
	if !lab_ref_option(base) && !lab_interface_option(base) do return nil
	return base
}

lab_ref_value :: proc(l: ^Lab_Lowering, e: ^Expr) -> (result: int, success: bool) {
	defer if success && l.assert_values != nil do l.assert_values[e] = {-1, result}
	t := lab_body_type(l, e)
	if l.early || !lab_nullable(t) do return 0, false
	if lab_handle_fallback(l, e) do return 0, false
	if res, ok := e.res.(Res_Call); ok && l.gen.ir_only != nil && res.f.owner != nil && res.f.owner.kind == .Interface {
		lab_ir_dispatch(l, e, res)
	}
	if site, ok := gf.fc.lab_dispatches[e]; ok do return lab_dispatch_call(l, e, site)
	if lab_interface_option(t) {
		// Only the Some constructor below can convert a concrete value.
		// Other paths must already carry a nullable pair.
		#partial switch _ in e.res {
		case Res_Local, Res_Unit, Res_Variant_Call, Res_Call, Res_Value_Call, Res_Const:
		case:
			_, field := e.v.(Field_Expr)
			index, indexed := e.v.(Index_Expr)
			// A strict list keeps it inline and its reader gives the box.
			if !field && !(indexed && !index.optional && l.gen.ir_only != nil) do return 0, false
		}
		lab_need_interface(l, t)
	}
	if v, ok := e.v.(Index_Expr); ok && !v.optional do return lab_list_read(l, e, v.base, v.index)
	if attempt, ok := e.v.(Try_Expr); ok do return lab_result_try(l, attempt.value)
	if field, ok := e.v.(Field_Expr); ok do return lab_option_field(l, e, field)
	if branch, ok := e.v.(If_Expr); ok do return lab_if_value(l, e, branch, .Obj)
	if match, ok := e.v.(Match_Expr); ok do return lab_match_value(l, match, .Obj)
	if pair, ok := e.v.(Binary); ok && pair.op == .Coalesce {
		// Both operands remain optional. A present left value already has
		// the result layout, including when the payload is a string.
		left := lab_body_type(l, pair.left)
		if lab_result_abi(left) && !lab_option_type(left) && !lab_ref_option(left) {
			return lab_result_default(l, pair, .Obj)
		}
		if !types_equal(t, left) || !types_equal(t, lab_body_type(l, pair.right)) do return 0, false
		return lab_ref_default(l, pair, .Obj, keep = true)
	}
	if conv, ok := e.res.(Res_Conversion); ok {
		call, is_call := e.v.(Call)
		if is_call && len(call.args) == 1 && !call.asks && call_made(call) == nil {
			arg := call.args[0].value
			if w := lab_wrapped_option(lab_body_type(l, arg)); w != nil && types_equal(t, w) && conv.info == t.info {
				return lab_expr(l, arg)
			}
		}
	}
	key := lab_record_key(t)
	#partial switch res in e.res {
	case Res_Const:
		if res.binding.at_start == nil && res.binding.const_value != nil && res.binding.const_value != e && lab_nullable(t) {
			return lab_ref_value(l, res.binding.const_value)
		}
		// A strict startup stores a nullable global as its pointer, or NULL for None.
		if res.binding.at_start != nil && l.gen.ir_only != nil && lab_nullable(t) && types_equal(res.binding.type, t) {
			return lab_global_literal(l, e, res.binding, .Obj)
		}
		return 0, false
	case Res_Local:
		if res.binding != nil && res.binding.boxed && res.binding != l.held_out {
			if _, lowered := l.box_locals[res.binding]; lowered do return lab_box_get(l, e, res.binding)
		}
		if res.binding == l.sql_watch && lab_pool_option(t) {
			return lab_text_call(l, e, {instance = "fn_pool_watch_get", result = .Obj, params = slice.clone([]Lab_Kind{.Obj}),
			                            records = slice.clone([]string{key, lab_watch_key()}), takes = make([]bool, 1),
			                            args = slice.clone([]int{l.locals[res.binding]})}), true
		}
		if res.binding in gf.fc.dropped {
			return lab_ref_none(l, e, key), true
		}
		if cell, held := l.defer_refs[res.binding]; held {
			return lab_text_call(l, e, {instance = lab_defer_ref_instance("fn_defer_ref_get", key), result = .Obj, params = slice.clone([]Lab_Kind{.Obj}),
			                            records = slice.clone([]string{key, lab_defer_key()}), takes = make([]bool, 1),
			                            args = slice.clone([]int{cell})}), true
		}
		id, found := l.locals[res.binding]
		if found && l.fn.code[id].kind == .Obj_Slot && types_equal(lab_binding_type(l, res.binding), t) {
			if l.gen.ir_only != nil && e in gf.fc.lab_moves && l.fn.code[id].op == .Slot {
				return lab_move_slot_local(l, e, id, .Obj), true
			}
			return lab_local_read(l, id, .Obj), true
		}
		return id, found && !res.binding.is_var && !res.binding.boxed && types_equal(lab_binding_type(l, res.binding), t) && l.fn.code[id].kind == .Obj
	case Res_Unit:
		if res.info != option_info || res.index != 1 do return 0, false
		return lab_ref_none(l, e, key), true
	case Res_Variant_Call:
		// The checker also writes Some for an implicitly lifted reference.
		if res.info != option_info || res.index != 0 || len(res.slots) != 1 || res.slots[0] == nil do return 0, false
		lab_ir_move_argument(l, res.slots[0])
		item := t.args[0]
		if lab_closure_type(item) {
			actual := lab_body_type(l, res.slots[0])
			if !lab_closure_type(actual) do return 0, false
			id := lab_expr(l, res.slots[0]) or_return
			if !types_equal(item, actual) do id = lab_closure_convert(l, res.slots[0], id, actual, item) or_return
			return lab_ref_some(l, e, t, id), true
		}
		kind := lab_kind(item, l.private_owner)
		if lab_interface(item) {
			kind = .Obj
		} else if kind == .Obj {
			if !lab_same_object(item, lab_body_type(l, res.slots[0])) do return 0, false
		}
		id := lab_expr(l, res.slots[0]) or_return
		if lab_interface(item) do id = lab_interface_coerce(l, res.slots[0], id, item) or_return
		if l.fn.code[id].kind != kind do return 0, false
		box := lab_ref_some(l, e, t, id)
		// Some took the payload temporary. Only a still-live place may
		// also be displayed on an assertion's failing edge.
		if l.gen.ir_only != nil && l.assert_values != nil && !lab_assert_live(l, id) do delete_key(l.assert_values, res.slots[0])
		return box, true
	case Res_Value_Call:
		if v, call := e.v.(Call); call {
			if lab_optional_indirect_site(l, e) do return lab_indirect_optional(l, e, v, res)
			return lab_indirect(l, e, v, res)
		}
	case Res_Call:
		if lab_ir_expecting(l, res) do return lab_ir_expect(l, e, res)
		if res.f.library == "prelude" && res.f.owner != nil && res.f.owner.is_prelude && res.f.owner.name == "Weak" {
			if result, ok := lab_weak_call(l, e, res); ok do return result, true
			return 0, false
		}
		if made := lab_variant_ok(l, res, t.args[0]); made != nil {
			if made == res.receiver {
				item := t.args[0]
				id := lab_union_construct(l, made, item, item.variant, nil, made.v.(Record_Lit).fields) or_return
				return lab_ref_some(l, e, t, id), true
			}
			id := lab_expr(l, made) or_return
			return lab_ref_some(l, e, t, id), true
		}
		if lab_lifted(l, e, res) {
			opt := lab_lifted_call(l, e, res) or_return
			return opt.value, true
		}
		// An actual option result, never the lifted result of chaining.
		if res.f.decl != nil && res.f.decl.is_extern do return lab_extern_call(l, e, res)
		if chain_is_optional(e) && res.f.library == "prelude" && res.f.owner != nil &&
		   res.f.owner.name == "string" && res.f.name == "slice" {
			return lab_lifted_slice(l, e, res)
		}
		if l.gen.ir_only != nil do lab_ir_callee(l, e, res)
		inst := gf.fc.lab_calls[e]
		if inst == nil || !lab_nullable(inst.ret) || lab_record_key(inst.ret) != key do return 0, false
		if res.receiver != nil && chain_is_optional(res.receiver) do return 0, false
		op := lab_call(l, e, false) or_return
		return lab_invoke(l, op), true
	}
	return 0, false
}

// A presence test or pattern reads the option and leaves its owner in the
// enclosing scope; last use alone doesn't make that a consuming move.
lab_ref_borrow_value :: proc(l: ^Lab_Lowering, e: ^Expr) -> (result: int, success: bool) {
	_, bound := e.res.(Res_Local)
	lent := bound && lab_moves(l, e)
	if lent do lab_lend(l, e)
	value, ok := lab_ref_value(l, e)
	if lent do lab_lent_end(l, e)
	return value, ok
}

lab_ref_none :: proc(l: ^Lab_Lowering, e: ^Expr, key: string) -> int {
	return lab_text_call(l, e, {instance = aprintf("fn_ref_none_%s", key), result = .Obj, records = slice.clone([]string{key})})
}

lab_ref_some :: proc(l: ^Lab_Lowering, e: ^Expr, t: ^Type, id: int) -> int {
	key, kind := lab_record_key(t), l.fn.code[id].kind
	layout := kind == .Obj ? lab_record_key(t.args[0]) : ""
	return lab_text_call(l, e, {instance = aprintf("fn_ref_some_%s", key), result = .Obj, records = slice.clone([]string{key, layout}),
	                            params = slice.clone([]Lab_Kind{kind}), takes = slice.clone([]bool{true}), args = slice.clone([]int{id})})
}

// Reinterpret a nullable pointer as another nullable payload layout with
// the same representation (for example Error? as string?) and take a new
// reference, so the source owner remains responsible for its own release.
lab_ref_cast :: proc(l: ^Lab_Lowering, e: ^Expr, from, to: ^Type, id: int) -> int {
	from_key, to_key := lab_record_key(from), lab_record_key(to)
	name := aprintf("fn_ref_cast_%s_%s", to_key, from_key)
	return lab_text_call(l, e, {instance = name, result = .Obj,
	                            records = slice.clone([]string{to_key, from_key}),
	                            params = slice.clone([]Lab_Kind{l.fn.code[id].kind}),
	                            takes = slice.clone([]bool{false}), args = slice.clone([]int{id})})
}

lab_ref_present :: proc(l: ^Lab_Lowering, e: ^Expr, id: int) -> int {
	return lab_ref_read(l, lab_body_type(l, e), id, e.pos, true)
}

lab_ref_get :: proc(l: ^Lab_Lowering, e: ^Expr, id: int) -> int {
	return lab_ref_read(l, lab_body_type(l, e), id, e.pos, false)
}

// A pattern may read an option projected from a field, without an Expr.
lab_ref_read :: proc(l: ^Lab_Lowering, t: ^Type, id: int, pos: Pos, present: bool) -> int {
	key, kind, layout := lab_record_key(t), Lab_Kind.Bool, ""
	if !present {
		kind = lab_interface_option(t) ? .Obj : lab_kind(t.args[0], l.private_owner)
		if kind == .Obj do layout = lab_record_key(t.args[0])
	}
	name := aprintf("fn_ref_%s_%s", present ? "present" : "get", key)
	append(&l.fn.calls, Lab_Call{instance = name, symbol = name, result = kind, records = slice.clone([]string{layout, key}),
	                            params = slice.clone([]Lab_Kind{.Obj}), takes = make([]bool, 1), args = slice.clone([]int{id})})
	return lab_invoke(l, {op = .Call, kind = kind, a = len(l.fn.calls) - 1, line = int(pos.line)})
}

lab_ref_bind :: proc(l: ^Lab_Lowering, e: ^Expr, opt: int, b: ^Binding) -> bool {
	if b == nil || b.boxed || b.is_var do return false
	t := lab_binding_type(l, b)
	if !types_equal(t, lab_body_type(l, e).args[0]) do return false
	// An argument's option lives through every exit: its payload is lent for as long, as the ordinary C reads it in place.
	if !l.early && l.fn.code[opt].op == .Arg && lab_kind(t) == .Obj && !lab_interface_option(lab_body_type(l, e)) && !lab_http_reader(l, t) && !lab_movable_owner(prune(t)) {
		key := lab_record_key(lab_body_type(l, e))
		name := aprintf("fn_ref_lend_%s", key)
		append(&l.fn.calls, Lab_Call{instance = name, symbol = name, result = .Obj, lent = true, records = slice.clone([]string{lab_record_key(t), key}),
		                            params = slice.clone([]Lab_Kind{.Obj}), takes = make([]bool, 1), args = slice.clone([]int{opt})})
		value := lab_invoke(l, {op = .Call, kind = .Obj, a = len(l.fn.calls) - 1, line = int(e.pos.line)})
		lab_end_expr(l)
		l.locals[b] = value
		return true
	}
	value := lab_ref_get(l, e, opt)
	lab_take(l, value)
	lab_end_expr(l)
	// A Part can be lent for the last time on either arm of the loop.
	// Keep its cleanup in a slot so only the selected arm clears it.
	if lab_http_reader(l, t) && t.info.name == "Part" {
		slot := lab_join_slot(l, .Obj)
		lab_join_store(l, slot, value, .Obj)
		value = slot
	} else if lab_kind(t) == .Obj do value = lab_db_slot(l, b, value)
	append(&l.owned, value)
	l.locals[b] = value
	return true
}

// Like lend_in_place, release the last owner immediately after the unary
// method, before testing its Result. The guard owns the temporary on panic.
lab_lend_part :: proc(l: ^Lab_Lowering, e, self: ^Expr) -> (result: int, success: bool) {
	local, ok := self.res.(Res_Local)
	if !ok || local.binding.is_var || local.binding.boxed || l.assert_values != nil do return 0, false
	b := local.binding
	slot, found := l.locals[b]
	if !found || l.fn.code[slot].kind != .Obj_Slot || !types_equal(lab_binding_type(l, b), lab_body_type(l, self)) do return 0, false
	// NULL is only for cleanup. Sibling arms still load their own live Part.
	empty := lab_ref_none(l, e, lab_record_key(lab_binding_type(l, b)))
	lab_take(l, empty)
	part := lab_join_value(l, slot, .Obj)
	lab_join_store(l, slot, empty, .Obj)
	l.locals[b] = part
	defer l.locals[b] = slot
	op := lab_call(l, e, false) or_return
	call := l.fn.calls[op.a]
	if len(call.args) != 1 || call.args[0] != part || call.takes[0] do return 0, false
	result = lab_invoke(l, op)
	// An ordinary C call releases its borrowed temporary inside lab_invoke.
	if at, found := slice.linear_search(l.temps[:], part); found {
		ordered_remove(&l.temps, at)
		lab_add(l, {op = .Release, a = part})
	}
	return result, true
}

// A temporary option must be released on both edges. The miss enters
// the else block or skips the then block; only success acquires a binding.
lab_ref_pass :: proc(l: ^Lab_Lowering, e: ^Expr, otherwise: ^Block, loop: ^Lab_Loop) -> (int, bool) {
	opt, ok := lab_ref_value(l, e)
	if !ok do return 0, false
	present := lab_ref_present(l, e, opt)
	return opt, lab_option_pass(l, present, otherwise, loop)
}

lab_option_pass :: proc(l: ^Lab_Lowering, present: int, otherwise: ^Block, loop: ^Lab_Loop) -> bool {
	pass := lab_add(l, {op = .When, a = present})
	saved := slice.clone(l.temps[:])
	defer delete(saved)
	lab_end_expr(l)
	if otherwise == nil {
		lab_add(l, {op = .Jump, target = -1})
	} else {
		falls, valid := lab_sequence(l, otherwise, loop, false)
		if !valid || falls do return false
	}
	l.fn.code[pass].target = len(l.fn.code)
	append(&l.temps, ..saved)
	return true
}

lab_ref_test :: proc(l: ^Lab_Lowering, e: ^Expr, b: ^Binding, otherwise: ^Block, loop: ^Lab_Loop) -> bool {
	opt, ok := lab_ref_pass(l, e, otherwise, loop)
	return ok && lab_ref_bind(l, e, opt, b)
}

lab_ref_return :: proc(l: ^Lab_Lowering, e: ^Expr) -> bool {
	id, ok := lab_ref_value(l, e)
	if !ok do return false
	lab_finish(l, id)
	lab_add(l, {op = .Return, a = id})
	return true
}

// Leave the option alive across both arms. Only a proven Some may be
// exposed as a payload, and the default can have effects or panic.
lab_ref_default :: proc(l: ^Lab_Lowering, pair: Binary, kind: Lab_Kind, keep := false) -> (result: int, success: bool) {
	left := pair.left
	// A wrapper's sole string is already the word the caller needs.
	if field, ok := left.v.(Field_Expr); ok && field_optional(field) && kind == .Str {
		t := lab_body_type(l, field.base)
		if lab_ref_option(t) && lab_string_wrapper(t.args[0]) && reads_held(t.args[0], field.name) do left = field.base
	}
	if !keep && lab_kind(lab_body_type(l, left).args[0]) != kind do return 0, false
	opt := lab_ref_value(l, left) or_return
	present := lab_ref_present(l, left, opt)
	slot := lab_join_slot(l, kind)
	miss := lab_add(l, {op = .Unless, a = present})
	value := opt
	if keep {
		// The original owner is still due on both edges.
		lab_add(l, {op = .Retain, a = opt})
	} else {
		value = lab_ref_get(l, left, opt)
		lab_take(l, value)
	}
	lab_add(l, {op = .Store, a = slot, b = value})
	skip := lab_add(l, {op = .Jump})
	l.fn.code[miss].target = len(l.fn.code)
	if !lab_join_arm(l, slot, pair.right, kind) do return 0, false
	l.fn.code[skip].target = len(l.fn.code)
	return lab_join_value(l, slot, kind), true
}

// Only omit a C adapter for an exact runtime operation. In particular,
// some and get name the option layout, not the payload layout. Keep the
// logical signature through verification; erase the keys only in lab_pack.
lab_ref_helper :: proc(call: ^Lab_Call) -> string {
	name := call.instance
	if !strings.has_prefix(name, "fn_ref_") || call.deferred || call.no_release do return ""
	if len(call.args) != len(call.params) || len(call.records) == 0 do return ""
	if lab_verify_signature({call.result, call.params, call.takes, call.records}) != "" do return ""
	result, to := call.result, call.records[0]
	if len(call.params) == 0 && result == .Obj && strings.trim_prefix(name, "fn_ref_none_") == to {
		return "lab_ref_none"
	}
	if len(call.params) != 1 do return ""
	param, from := call.params[0], call.records[1]
	if call.takes[0] {
		if result == .Obj && strings.trim_prefix(name, "fn_ref_some_") == to {
			if param == .Obj do return "lab_ref_some_obj"
			if param == .Str do return "lab_ref_some_str"
		}
		return ""
	}
	if param != .Obj do return ""
	if result == .Bool && strings.trim_prefix(name, "fn_ref_present_") == from do return "lab_ref_present"
	if result == .Obj && call.lent && strings.trim_prefix(name, "fn_ref_lend_") == from do return "lab_ref_some_obj"
	if strings.trim_prefix(name, "fn_ref_get_") == from {
		if result == .Obj do return "lab_ref_get_obj"
		if result == .Str do return "lab_ref_get_str"
	}
	if result == .Obj && strings.has_prefix(name, "fn_ref_cast_") && name == tprintf("fn_ref_cast_%s_%s", to, from) {
		return "lab_ref_cast"
	}
	return ""
}

lab_ref_intrinsic :: proc(call: ^Lab_Call) -> string {
	if !strings.has_prefix(call.symbol, "lab_intrinsic_") || call.symbol[len("lab_intrinsic_"):] != call.instance do return ""
	return lab_ref_helper(call)
}

lab_ref_bridge :: proc(out: ^strings.Builder, name: string) -> bool {
	switch {
	case strings.has_prefix(name, "fn_ref_present_"): strings.write_string(out, "return sl_a0 != NULL; }\n")
	case strings.has_prefix(name, "fn_ref_none_"): strings.write_string(out, "return NULL; }\n")
	case strings.has_prefix(name, "fn_ref_some_"), strings.has_prefix(name, "fn_ref_lend_"): strings.write_string(out, "return sl_a0; }\n")
	case strings.has_prefix(name, "fn_ref_get_"), strings.has_prefix(name, "fn_ref_cast_"):
		strings.write_string(out, "sl_retain(sl_a0); return sl_a0; }\n")
	case: return false
	}
	return true
}
