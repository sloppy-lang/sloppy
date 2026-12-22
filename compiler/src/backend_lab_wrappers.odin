package sloppy

import "core:slice"

// A type of one value around a held representation (an interface, another
// such wrapper, a closed set or an option) keeps the base C layout but
// travels through the IR in a counted box, like a Result or interface.
lab_wrapper_base :: proc(t: ^Type) -> ^Type {
	t := prune(t)
	if t == nil || !is_one_value(t) || t.info.base == nil do return nil
	if len(t.args) != len(t.info.params) do return nil
	return prune(subst(t.info.base, t.info.params, t.args))
}

// The value a chain of one-value wrappers holds. Unlike lab_wrapper_base,
// this follows nested wrappers to the representation both share.
lab_wrapper_leaf :: proc(t: ^Type) -> ^Type {
	cur := prune(t)
	if cur == nil || !is_one_value(cur) do return cur
	for i := 0; i < 16 && cur != nil && is_one_value(cur) && cur.info.base != nil; i += 1 {
		if len(cur.args) != len(cur.info.params) do return nil
		next := prune(subst(cur.info.base, cur.info.params, cur.args))
		if next == nil || types_equal(next, cur) do break
		cur = next
	}
	return cur
}

lab_held_wrapper :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t == nil || !is_one_value(t) || t.info.kind != .Distinct || t.info.base == nil do return false
	if t.info.is_prelude || t.info.is_opaque do return false
	if lab_string_wrapper(t) || lab_heap_wrapper(t) || lab_nominal_int(t) || lab_float_word(t) || lab_decimal_type(t) do return false
	if lab_wrapped_option(t) != nil do return false
	base := lab_wrapper_base(t)
	if base == nil || base.kind == .Param do return false
	if lab_interface(base) do return true
	if lab_reply_set(base) || base.kind == .Set || lab_held_wrapper(base) do return true
	if lab_result_type(base) || lab_field_option(base) || lab_held_option(base) || lab_option_type(base) || lab_nullable(base) do return true
	return false
}

// A wrapper constructor is its base value in memory; convert the argument
// to the base representation first when needed.
lab_wrapper_value :: proc(l: ^Lab_Lowering, e: ^Expr, v: Call, t: ^Type) -> (result: int, success: bool) {
	if call_made(v) != nil || len(v.args) != 1 || v.args[0].value == nil do return 0, false
	arg := v.args[0].value
	base := lab_wrapper_base(t)
	actual := lab_body_type(l, arg)
	if base == nil do return 0, false
	if lab_nullable(base) && types_equal(actual, base) {
		id := lab_expr(l, arg) or_return
		if l.fn.code[id].kind != .Obj do return 0, false
		key := lab_record_key(t)
		call := Lab_Call{instance = aprintf("fn_wrapper_wrap_%s_%s", key, gf.fc.name), result = .Obj,
		                 params = slice.clone([]Lab_Kind{.Obj}), takes = slice.clone([]bool{lab_interface_option(base)}),
		                 args = slice.clone([]int{id}), records = slice.clone([]string{key, lab_record_key(base)})}
		return lab_shape_call(l, {.JsonWrap, t, 0, 0, "", nil}, call, int(e.pos.line)), true
	}
	if lab_option_type(base) && types_equal(actual, base) {
		opt := lab_option(l, arg) or_return
		key := lab_record_key(t)
		call := Lab_Call{instance = aprintf("fn_wrapper_wrap_%s_%s", key, gf.fc.name), result = .Obj,
		                 params = slice.clone([]Lab_Kind{.Bool, .I64}), takes = make([]bool, 2),
		                 args = slice.clone([]int{opt.present, opt.value}), records = slice.clone([]string{key, "", ""})}
		return lab_shape_call(l, {.JsonWrap, t, 0, 0, "", nil}, call, int(e.pos.line)), true
	}
	id: int
	if types_equal(actual, base) do id = lab_expr(l, arg) or_return
	else if lab_interface(base) do id = lab_maybe_interface(l, arg, base) or_return
	else if lab_reply_set(base) && lab_option_type(actual) do id = lab_set_expr(l, arg, base) or_return
	else if lab_reply_set(base) || base.kind == .Set {
		if lab_number_type(actual) do id = lab_number_value(l, arg, actual) or_return
		else if lab_char_type(actual) do id = lab_char_value(l, arg) or_return
		else if lab_float_word(actual) do id = lab_float_value(l, arg) or_return
		else do id = lab_expr(l, arg) or_return
		id = lab_set_coerce(l, arg, id, base) or_return
	} else do return 0, false
	if l.fn.code[id].kind != .Obj do return 0, false
	return id, true
}

lab_held_wrapper_value :: proc(l: ^Lab_Lowering, e: ^Expr) -> (result: int, success: bool) {
	if made := lab_made(l, e); made != nil do return lab_held_wrapper_value(l, made)
	t := lab_body_type(l, e)
	#partial switch v in e.v {
	case If_Expr: return lab_if_value(l, e, v, .Obj, result_type = t)
	case Match_Expr: return lab_match_value(l, v, .Obj, result_type = t)
	case Field_Expr: return lab_option_field(l, e, v)
	case Try_Expr: return lab_result_try(l, v.value)
	case Index_Expr: if !v.optional do return lab_list_read(l, e, v.base, v.index)
	case Call:
		if conv, ok := e.res.(Res_Conversion); ok && conv.info == t.info {
			return lab_wrapper_value(l, e, v, t)
		}
		if res, ok := e.res.(Res_Value_Call); ok do return lab_indirect(l, e, v, res)
	}
	if local, ok := e.res.(Res_Local); ok {
		if id, boxed := lab_box_read(l, e); boxed do return id, true
		b := local.binding
		if slot, found := l.list_slots[b]; found && types_equal(lab_binding_type(l, b), t) {
			return lab_list_index(l, slot.key, .Obj, t, slot.holder, slot.index, e.pos), true
		}
		id, found := l.locals[b]
		if found && b.is_var && !b.boxed && l.fn.code[id].op == .Slot && types_equal(lab_binding_type(l, b), t) do return lab_local_read(l, id, .Obj), true
		return id, found && !b.is_var && !b.boxed && types_equal(lab_binding_type(l, b), t) && l.fn.code[id].kind == .Obj
	}
	if id, named, made := lab_held_const(l, e); named do return id, made
	res, ok := e.res.(Res_Call)
	if ok && e in gf.fc.lab_calls {
		if res.receiver != nil && chain_is_optional(res.receiver) do return {}, false
		op := lab_call(l, e, false) or_return
		return lab_invoke(l, op), true
	}
	return 0, false
}

lab_wrapped_interface :: proc(t: ^Type) -> bool {
	w := lab_wrapped_option(t)
	return w != nil && lab_interface_option(w)
}
