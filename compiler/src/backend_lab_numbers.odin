package sloppy

import "core:slice"
import "core:strconv"

// Widen at the ABI boundary only. In particular, don't give these types
// lab_kind "i64": their arithmetic, fields and list layouts aren't int's.
lab_narrow_int :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t != nil && t.kind == .Prim && t.prim in bit_set[Prim]{.I8, .I16, .I32, .U8, .U16, .U32}
}

lab_u64_type :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t != nil && t.kind == .Prim && t.prim == .U64
}

// `i64`, a word as `int` is, but a type of its own, which only C's `int64_t` is declared as.
lab_i64_type :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t != nil && t.kind == .Prim && t.prim == .I64
}

lab_nominal_int_base :: proc(t: ^Type) -> ^Type {
	t := prune(t)
	if t == nil || !is_one_value(t) do return nil
	if lab_duration(t) do return nil
	for i := 0; i < 16 && t != nil && is_one_value(t) && t.info.base != nil; i += 1 {
		if len(t.args) != len(t.info.params) do return nil
		next := prune(subst(t.info.base, t.info.params, t.args))
		if next == nil || types_equal(next, t) do break
		t = next
	}
	if t != nil && t.kind == .Var && t.literal == .Int do t = t_int
	if t == nil || t.kind != .Prim || !is_int_prim(t.prim) do return nil
	return t
}

lab_nominal_int :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t == nil || !is_one_value(t) do return false
	if lab_duration(t) do return true
	info := t.info
	if info.is_prelude || info.type_decl == nil || info.literal_checker != nil do return false
	return lab_nominal_int_base(t) != nil
}

// These primitives use one word in IR but need their concrete type in C.
// In particular f32 travels as its 32 bits, zero-extended.
lab_number_prim :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t != nil && t.kind == .Prim && (t.prim != .Int && is_int_prim(t.prim) || t.prim == .F32) || lab_f32_type(t)
}

lab_number_type :: proc(t: ^Type) -> bool {return lab_nominal_int(t) || lab_number_prim(t)}

// Keep the whole option in its ordinary layout. In particular an absent
// value can't be encoded by any float bit pattern or by a decimal zero.
lab_numeric_option :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t == nil || t.kind != .Named || t.info != option_info || len(t.args) != 1 do return false
	return lab_numeric_payload(t.args[0])
}

lab_numeric_payload :: proc(t: ^Type) -> bool {
	return lab_decimal_type(t) || lab_float_word(t) || lab_number_prim(t)
}

lab_boxed_number :: proc(t: ^Type) -> bool {return lab_decimal_type(t) || lab_numeric_option(t)}

// The typed C entry or checked adapter sign- or zero-extends a narrow
// number. A u64 instead keeps its bits for the unsigned bridges only.
// Direct calls must agree on the original type, not just the wire signature.
lab_number_base :: proc(t: ^Type) -> ^Type {
	t := prune(t)
	if lab_nominal_int(t) && t.info.base != nil do return prune(subst(t.info.base, t.info.params, t.args))
	return t
}

// An operand of a nominal number may have been checked as the wrapper or
// as its base word, as with `Quantity(3) * 2`.
lab_number_operand :: proc(l: ^Lab_Lowering, e: ^Expr, expected: ^Type) -> (result: int, success: bool) {
	actual := lab_body_type(l, e)
	if types_equal(actual, expected) do return lab_number_value(l, e, expected)
	base := lab_number_base(expected)
	if lab_nominal_int(expected) && types_equal(actual, base) {
		if lab_kind(base) == .I64 do return lab_expr(l, e)
		return lab_number_value(l, e, base)
	}
	// An untyped integer literal beside an Arithmetic wrapper keeps its
	// contextual integer type; read its word without a conversion.
	if lab_nominal_int(expected) && actual.kind == .Var && actual.literal == .Int {
		lit := prune(actual)
		_ = lit
		id, ok := lab_expr(l, e)
		return id, ok && l.fn.code[id].kind == .I64
	}
	return 0, false
}

lab_number_rule :: proc(l: ^Lab_Lowering, e: ^Expr, expected: ^Type, value: int) -> (result: int, success: bool) {
	t := prune(expected)
	if !lab_nominal_int(t) || rule_of(t.info) == nil || e.rule_proved || gf.in_decoder do return value, true
	return lab_ir_check_value(l, e, t, value)
}

lab_number_value :: proc(l: ^Lab_Lowering, e: ^Expr, expected: ^Type) -> (result: int, success: bool) {
	if made := lab_made(l, e); made != nil do return lab_number_value(l, made, expected)
	defer if success && l.assert_values != nil do lab_assert_note(l, e, {-1, result})
	if e == nil do return 0, false
	actual := lab_body_type(l, e)
	if actual != nil && actual.kind == .Var && actual.literal == .Int do actual = t_int
	expected := prune(expected)
	nominal := lab_nominal_int(expected)
	base := lab_nominal_int_base(expected)
	// Arithmetic on a nominal wrapper also accepts what it holds.
	if !types_equal(actual, expected) && !(nominal && base != nil && types_equal(actual, base)) {
		return 0, false
	}
	made := nominal && base != nil && types_equal(actual, expected)
	math_type := base != nil ? base : expected
	if lab_duration(expected) {
		// Duration? travels as a presence bit and a word, not a held box.
		#partial switch _ in e.v {
		case Binary, If_Expr, Match_Expr: return lab_duration_expr(l, e)
		}
	}
	if lab_f32_type(expected) {
		if literal := lab_float_digits(e, l); literal != "" {
			return lab_ir_real(l, literal, true)
		}
	}
	#partial switch v in e.v {
	case If_Expr: return lab_if_value(l, e, v, .I64, result_type = expected)
	case Match_Expr: return lab_match_value(l, v, .I64, result_type = expected)
	case Block_Expr:
		return lab_block_value(l, e, v, .I64, result_type = prune(expected))
	case Ident:
		if res, ok := e.res.(Res_Const); ok {
			b := res.binding
			if b.at_start != nil {
				if !types_equal(b.type, expected) do return 0, false
				name := l.gen.lets[b]
				name = lab_ir_global(b)
				if name == "" do return 0, false
				call := Lab_Call{instance = aprintf("fn_static_%s_%d", gf.fc.name, len(l.fn.calls)), result = .I64, no_unwind = true}
				l.globals[call.instance] = name
				return lab_text_call(l, e, call), true
			}
			value := b.const_value
			if value != nil && value != e {
				if types_equal(lab_body_type(l, value), expected) do return lab_number_value(l, value, expected)
				if nominal && types_equal(lab_body_type(l, value), base) do return lab_number_value(l, value, base)
			}
			return 0, false
		}
		local, ok := e.res.(Res_Local)
		if !ok do return 0, false
		if local.binding != nil && local.binding.boxed {
			if _, lowered := l.box_locals[local.binding]; lowered {
				id, read := lab_box_get(l, e, local.binding)
				return id, read && l.fn.code[id].kind == .I64
			}
		}
		id, bound := l.numbers[local.binding]
		if cell, deferred := lab_deferred_word(l, e); deferred do return cell, true
		if bound && l.fn.code[id].op == .Slot do return lab_add(l, {op = .Load, kind = .I64, a = id}), true
		if !bound && (lab_number_type(expected) || lab_kind(expected) == .I64) {
			// Some, Ok and loop bindings already have ordinary scalar IDs.
			id, bound = l.locals[local.binding]
			return id, bound && l.fn.code[id].kind == .I64
		}
		return id, bound
	case Try_Expr:
		return lab_result_try(l, v.value)
	case Index_Expr:
		if v.optional do return 0, false
		return lab_list_read(l, e, v.base, v.index)
	case Field_Expr:
		if field_optional(v) do return 0, false
		base := lab_body_type(l, v.base)
		if base != nil && prune(base).kind == .Named && lab_f32_type(base) && reads_held(base, v.name) do return lab_number_value(l, v.base, base)
		if base != nil && lab_nominal_int(base) {
			if reads_held(base, v.name) do return lab_number_value(l, v.base, base)
			inner := prune(lab_wrapper_base(base))
			if inner != nil && lab_nominal_int(inner) && reads_held(inner, v.name) {
				return lab_number_value(l, v.base, base)
			}
		}
		if base != nil && lab_union(base) {
			id, ok := lab_variant_field(l, e, v, base)
			return id, ok && l.fn.code[id].kind == .I64
		}
		if base == nil || base.kind != .Named || base.info.kind != .Record do return 0, false
		if lab_f32_type(expected) {
			if !lab_extern_struct(base) do return lab_option_field(l, e, v)
			return lab_extern_float_field(l, e, v)
		}
		return lab_field(l, e, v, .I64)
	case Int_Lit:
		// The checker range-checks a literal in its contextual type.
		if lab_u64_type(math_type) {
			if len(v.text) > 1 && v.text[0] == '0' && v.text[1] != 'x' do return 0, false
			n := strconv.parse_u64(v.text) or_return
			return lab_add(l, {op = .Const, kind = .I64, value = i64(n)}), true
		}
		n, ok := lab_integer(v.text)
		if !ok || n < 0 || math_type.kind != .Prim || !is_int_prim(math_type.prim) do return 0, false
		value := lab_add(l, {op = .Const, kind = .I64, value = n})
		if made do return lab_decimal_rule(l, e, expected, value)
		if nominal do return lab_number_rule(l, e, expected, value)
		return value, true
	case Unary:
		if v.op == .Neg && lab_f32_type(expected) {
			a := lab_number_value(l, v.value, expected) or_return
			return lab_decimal_rule(l, e, expected, lab_single_call(l, e, "neg", {a}))
		}
		if v.op == .Bit_Not && math_type.kind == .Prim && is_int_prim(math_type.prim) {
			a := lab_number_operand(l, v.value, expected) or_return
			mask := lab_add(l, {op = .Const, kind = .I64, value = -1})
			value := lab_math_call(l, .Bit_Xor, a, mask, e.pos, math_type)
			if made do return lab_decimal_rule(l, e, expected, value)
			if nominal do return lab_number_rule(l, e, expected, value)
			return value, true
		}
		if v.op != .Neg || math_type.kind != .Prim || !is_int_prim(math_type.prim) do return 0, false
		value: int
		if literal, ok := v.value.v.(Int_Lit); ok {
			n := lab_integer(literal.text, true) or_return
			value = lab_add(l, {op = .Const, kind = .I64, value = n})
		} else {
			a := lab_add(l, {op = .Const, kind = .I64})
			b := lab_number_operand(l, v.value, expected) or_return
			value = lab_math_call(l, .Sub, a, b, e.pos, math_type)
		}
		if made do return lab_decimal_rule(l, e, expected, value)
		if nominal do return lab_number_rule(l, e, expected, value)
		return value, true
	case Binary:
		if v.op == .Coalesce do return lab_result_default(l, v, .I64)
		if lab_f32_type(expected) {
			name := lab_float_arithmetic(v.op)
			if name == "" do return 0, false
			a := lab_number_operand(l, v.left, expected) or_return
			b := lab_number_operand(l, v.right, expected) or_return
			return lab_decimal_rule(l, e, expected, lab_single_call(l, e, name, {a, b}))
		}
		if math_type.kind != .Prim || !is_int_prim(math_type.prim) do return 0, false
		#partial switch v.op {
		case .Add, .Sub, .Mul, .Div, .Rem, .Add_Wrap, .Sub_Wrap, .Mul_Wrap, .Bit_And, .Bit_Or, .Bit_Xor, .Shl, .Shr:
			a := lab_number_operand(l, v.left, expected) or_return
			b: int
			if (v.op == .Shl || v.op == .Shr) && lab_kind(lab_body_type(l, v.right)) == .I64 {
				b = lab_expr(l, v.right) or_return
			} else do b = lab_number_operand(l, v.right, expected) or_return
			value := lab_math_call(l, v.op, a, b, e.pos, math_type)
			if made do return lab_decimal_rule(l, e, expected, value)
			if nominal do return lab_number_rule(l, e, expected, value)
			return value, true
		}
	case Call:
		if call_made(v) != nil do return 0, false
		if conv, ok := e.res.(Res_Conversion); ok do return lab_number_conversion(l, e, v, conv)
		if res, ok := e.res.(Res_Value_Call); ok do return lab_indirect(l, e, v, res)
		if res, ok := e.res.(Res_Call); ok && lab_expected_rule(l, res, expected) do return lab_ruled_value(l, res.receiver)
		if res, ok := e.res.(Res_Call); ok && lab_ir_expecting(l, res) do return lab_ir_expect(l, e, res)
		if res, ok := e.res.(Res_Call); ok && res.f.decl != nil && res.f.decl.is_extern {
			if lab_u64_type(expected) {
				if res.f.library == "prelude" && res.f.decl.c_sig != nil && res.f.decl.c_sig.checked {
					return lab_json_call(l, e, res)
				}
				return lab_extern_call(l, e, res)
			}
			if lab_narrow_int(expected) || lab_i64_type(expected) || lab_f32_type(expected) do return lab_extern_call(l, e, res)
			return 0, false
		}
		if site, found := lab_dispatch_word(l, e); found do return lab_dispatch_call(l, e, site)
		if res, ok := e.res.(Res_Call); ok do lab_ir_callee(l, e, res)
		op := lab_call(l, e, false) or_return
		return lab_invoke(l, op), true
	}
	return 0, false
}

// The interface's method that `e` calls, as `order.id()`, where what it gives is lowered apart: a `UserId`, or a `UserId?`.
lab_dispatch_word :: proc(l: ^Lab_Lowering, e: ^Expr) -> (site: Lab_Dispatch, found: bool) {
	res := e.res.(Res_Call) or_return
	if res.f.owner != nil && res.f.owner.kind == .Interface do lab_ir_dispatch(l, e, res)
	site, found = gf.fc.lab_dispatches[e]
	return
}

// A type whose values are kept as a word by a map of their own beside `locals`: an int of a width or a type of one's own, a float, a char.
lab_word_number :: proc(t: ^Type) -> bool {return lab_number_type(t) || lab_duration(t) || lab_float_word(t) || lab_char_type(t)}

// A binding of one that a defer reads, which is in a cell the defer has too.
lab_deferred_word :: proc(l: ^Lab_Lowering, e: ^Expr) -> (result: int, found: bool) {
	local := e.res.(Res_Local) or_return
	cell := l.defer_ints[local.binding] or_return
	return lab_text_call(l, e, {instance = "fn_defer_i64_get", result = .I64, no_unwind = true,
	    params = slice.clone([]Lab_Kind{.Obj}), records = slice.clone([]string{"", lab_defer_key()}),
	    takes = make([]bool, 1), args = slice.clone([]int{cell})}), true
}

// The `compare` that `<` and the others ask, for a type over a number or a text that has one of its own.
lab_method_ordered :: proc(l: ^Lab_Lowering, v: Binary, t: ^Type) -> ^Fn_Info {
	if v.op != .Lt && v.op != .Le && v.op != .Gt && v.op != .Ge do return nil
	if lab_duration(t) do return nil // the prelude's own, whose order is its number's
	return lab_word_number(t) || lab_string_wrapper(t) || lab_decimal_type(t) ? order_method(t) : nil
}

lab_method_compare :: proc(l: ^Lab_Lowering, e: ^Expr, v: Binary, t: ^Type, method: ^Fn_Info) -> (result: int, success: bool) {
	read :: proc(l: ^Lab_Lowering, e: ^Expr, t: ^Type) -> (int, bool) {
		if lab_float_word(t) do return lab_float_value(l, e)
		if lab_number_type(t) do return lab_number_operand(l, e, t)
		return lab_expr(l, e)
	}
	if lab_assert_late_read(l, v) || !types_equal(t, lab_body_type(l, v.right)) do return 0, false
	a := read(l, v.left, t) or_return
	b := read(l, v.right, t) or_return
	inst := lab_ir_instance(method, own_params(method), prune(t).args)
	kind := l.fn.code[a].kind
	if l.fn.code[b].kind != kind || len(inst.params) != 2 do return 0, false
	call := Lab_Call{instance = inst.name, symbol = inst.name, result = .I64, params = slice.clone([]Lab_Kind{kind, kind}),
	                 takes = make([]bool, 2), args = slice.clone([]int{a, b}), records = make([]string, 3)}
	for id, i in call.args {
		if kind == .Obj do call.records[i+1] = lab_record_key(t)
		if !lab_reference(kind) || lab_decimal_type(t) || param_borrowed(method, i) do continue // a decimal's box is only lent
		call.takes[i] = true
		lab_add(l, {op = .Retain, a = id})
		append(&l.temps, id)
	}
	call.no_release = !call.takes[0] && !call.takes[1]
	append(&l.fn.calls, call)
	order := lab_invoke(l, {op = .Call, kind = .I64, a = len(l.fn.calls) - 1, line = int(e.pos.line)})
	op := v.op == .Lt ? Lab_Opcode.Lt : v.op == .Le ? .Le : v.op == .Gt ? .Gt : .Ge
	return lab_add(l, {op = op, kind = .Bool, a = order, b = lab_add(l, {op = .Const, kind = .I64})}), true
}

// The operator of `op=`.
lab_assign_op :: proc(v: Assign_Stmt) -> (op: Binary_Op, ok: bool) {
	#partial switch v.op {
	case .Add: return .Add, true
	case .Sub: return .Sub, true
	case .Mul: return .Mul, true
	case .Div: return .Div, true
	case .Rem: return .Rem, true
	case .Bit_And: return .Bit_And, true
	case .Bit_Or: return .Bit_Or, true
	case .Bit_Xor: return .Bit_Xor, true
	case .Shl: return .Shl, true
	case .Shr: return .Shr, true
	}
	return .Add, false
}

// What `x op= y` makes, for an `x` of a type that's kept as a word, from what it was and what `y` is: checked at the edges of its own type and
// not a word's, by its floats' arithmetic if it's one of those, and by its rule if it has one.
lab_updated :: proc(l: ^Lab_Lowering, v: Assign_Stmt, t: ^Type, old, value: int) -> (result: int, ok: bool) {
	op := lab_assign_op(v) or_return
	t, pos := prune(t), v.target.pos
	if t.kind == .Var && t.literal == .Int do t = t_int // `var x = 13`, which nothing else says the type of
	if lab_decimal_type(t) {
		if op != .Add && op != .Sub && op != .Mul && op != .Div && op != .Rem do return 0, false
		return lab_decimal_rule(l, v.target, t, lab_decimal_call(l, v.target, {op = op}, {old, value}))
	}
	if lab_float_word(t) || lab_f32_type(t) {
		name := lab_float_arithmetic(op)
		if name == "" do return 0, false
		made := lab_f32_type(t) ? lab_single_call(l, v.target, name, {old, value}) : lab_float_call(l, pos, name, .I64, {old, value})
		return lab_decimal_rule(l, v.target, t, made)
	}
	if types_equal(t, t_int) {
		#partial switch op {
		case .Add, .Sub, .Mul:
			name := op == .Add ? Lab_Opcode.Add : op == .Sub ? Lab_Opcode.Sub : Lab_Opcode.Mul
			return lab_add(l, {op = name, kind = .I64, a = old, b = value, line = int(pos.line)}), true
		}
		return lab_math_call(l, op, old, value, pos), true
	}
	if !lab_number_type(t) do return 0, false
	base := lab_nominal_int_base(t)
	made := lab_math_call(l, op, old, value, pos, base != nil ? base : t)
	if base == nil do return made, true
	return lab_decimal_rule(l, v.target, t, made)
}

// `e` in the box a `t` that's held in one here is in, made a `t` where it's something that goes where one is wanted.
lab_held_value :: proc(l: ^Lab_Lowering, e: ^Expr, t: ^Type) -> (result: int, ok: bool) {
	if lab_interface(t) do return lab_maybe_interface(l, e, t)
	if lab_reply_set(t) do return lab_set_expr(l, e, t)
	id := lab_expr(l, e) or_return
	if lab_result_abi(t) do return lab_result_coerce(l, e, id, t)
	return id, types_equal(t, lab_body_type(l, e)) && l.fn.code[id].kind == .Obj
}

// What `y` is in `x = y` and `x op= y`, for the same types, and in `x = y` for one that's held in a box.
lab_update_value :: proc(l: ^Lab_Lowering, v: Assign_Stmt, t: ^Type) -> (result: int, ok: bool) {
	if lab_result_inner(t) {
		if op, updates := lab_assign_op(v); updates {
			if !lab_decimal_type(t) do return 0, false
			return lab_decimal_rhs(l, op, v.value)
		}
		return lab_held_value(l, v.value, t)
	}
	switch {
	case lab_float_word(t): result, ok = lab_float_value(l, v.value)
	case lab_number_type(t): result, ok = lab_number_operand(l, v.value, prune(t))
	case lab_char_type(t): result, ok = lab_char_value(l, v.value)
	case: result, ok = lab_expr(l, v.value)
	}
	return result, ok && l.fn.code[result].kind == .I64
}

// A signed comparison orders all the narrower extended integers correctly.
// For u64 flip the top bit first, mapping 0..max to min(i64)..max(i64).
lab_integer_pair :: proc(l: ^Lab_Lowering, v: Binary, t: ^Type) -> (a, b: int, success: bool) {
	a = lab_number_operand(l, v.left, t) or_return
	b = lab_number_operand(l, v.right, t) or_return
	if lab_u64_type(t) && v.op != .Eq && v.op != .Ne {
		mask := lab_add(l, {op = .Const, kind = .I64, value = min(i64)})
		a = lab_math_call(l, .Bit_Xor, a, mask, v.left.pos)
		b = lab_math_call(l, .Bit_Xor, b, mask, v.right.pos)
	}
	return a, b, true
}

Lab_Conversion :: struct {
	name: string,
	from: Prim,
	target: ^Type,
	pos: Pos,
}

lab_number_conversion :: proc(l: ^Lab_Lowering, e: ^Expr, v: Call, res: Res_Conversion) -> (result: int, success: bool) {
	target := lab_body_type(l, e)
	if call_made(v) != nil || v.asks || v.unchecked || len(v.args) != 1 || res.info != target.info {
		return 0, false
	}
	if len(res.args) != 0 {
		if len(res.args) != len(target.args) do return 0, false
		for a, i in res.args {
			if !lab_same_literal_layout(subst(a, gf.fc.from, gf.fc.to), target.args[i]) do return 0, false
		}
	}
	arg := v.args[0].value
	if lab_nominal_int(target) {
		if target.info.type_decl.rule != nil do return lab_wrapper(l, e, v, res)
		base := prune(lab_wrapper_base(target))
		if base != nil && base.kind == .Var && base.literal == .Int do base = t_int
		actual := lab_body_type(l, arg)
		if actual != nil && actual.kind == .Var && actual.literal == .Int do actual = t_int
		if base != nil && types_equal(actual, base) {
			if lab_kind(actual) == .I64 do return lab_expr(l, arg)
			return lab_number_value(l, arg, base)
		}
		if lab_kind(actual) == .I64 {
			id := lab_expr(l, arg) or_return
			if base == nil || lab_kind(base) == .I64 do return id, true
			return lab_numeric_cast(l, e, id, .Int, base), true
		}
		if lab_number_type(actual) || lab_number_prim(actual) {
			return lab_number_value(l, arg, actual)
		}
		return 0, false
	}
	// A one-value type over `f32` holds it as it is, and one with a rule asks it, as one over `float` does.
	if target.kind == .Named && lab_f32_type(target) {
		if rule_of(target.info) != nil do return lab_wrapper(l, e, v, res)
		actual := lab_body_type(l, arg)
		if !lab_f32_type(actual) do return 0, false
		return lab_number_value(l, arg, actual)
	}
	if target.kind != .Prim || !is_int_prim(target.prim) && !is_float_prim(target.prim) do return 0, false
	source := lab_body_type(l, arg)
	id: int
	from: Prim
	if is_decimal(source) {
		id = lab_expr(l, arg) or_return
		from = .Decimal
	} else if lab_float_type(source) {
		id = lab_float_value(l, arg) or_return
		from = .Float
	} else if lab_number_prim(source) {
		id = lab_number_value(l, arg, source) or_return
		from = source.prim
	} else {
		if lab_kind(source) != .I64 do return 0, false
		id = lab_expr(l, arg) or_return
		from = .Int
	}
	if from == target.prim || is_int_prim(from) && from != .U64 && (target.prim == .Int || target.prim == .I64) do return id, true
	return lab_numeric_cast(l, e, id, from, target), true
}

lab_numeric_cast :: proc(l: ^Lab_Lowering, e: ^Expr, id: int, from: Prim, target: ^Type) -> int {
	// One checked cast per site, using the original location.
	name := aprintf("fn_convert_%s_%d", gf.fc.name, len(l.fn.calls))
	append(&l.conversions, Lab_Conversion{name, from, target, e.pos})
	call := Lab_Call{instance = name, symbol = name, result = .I64, params = slice.clone([]Lab_Kind{l.fn.code[id].kind}),
	                 takes = make([]bool, 1), args = slice.clone([]int{id})}
	// Every number is some `float`, and every whole one some `f32`.
	call.no_unwind = target.prim == .Float || target.prim == .F32 && is_int_prim(from)
	if from == .Decimal do call.records = slice.clone([]string{"", lab_record_key(t_decimal)})
	return lab_text_call(l, e, call)
}
