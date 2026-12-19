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
	if l.early || !lab_nominal_int(t) || rule_of(t.info) == nil || e.rule_proved || gf.in_decoder do return value, true
	if l.gen.ir_only != nil do return lab_ir_check_value(l, e, t, value)
	if gf.fc.lab_rules[e].why == "" do return 0, false
	return lab_check_rule(l, e, t, value)
}

lab_number_value :: proc(l: ^Lab_Lowering, e: ^Expr, expected: ^Type) -> (result: int, success: bool) {
	defer if success && l.assert_values != nil do l.assert_values[e] = {-1, result}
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
	if l.early && (lab_duration(expected) || lab_f32_type(expected)) do return 0, false
	if lab_duration(expected) {
		// Duration? travels as a presence bit and a word, not a held box.
		#partial switch _ in e.v {
		case Binary, If_Expr, Match_Expr: return lab_duration_expr(l, e)
		}
	}
	if lab_f32_type(expected) {
		if literal := lab_float_digits(e, l); literal != "" {
			if l.gen.ir_only != nil do return lab_ir_real(l, literal, true)
			return lab_single_call(l, e, aprintf("literal_%s", sha256_hex(transmute([]u8)literal)), literal, nil), true
		}
	}
	#partial switch v in e.v {
	case If_Expr: return lab_if_value(l, e, v, .I64, result_type = expected)
	case Match_Expr: return lab_match_value(l, v, .I64, result_type = expected)
	case Block_Expr:
		if !l.early do return lab_block_value(l, e, v, .I64, result_type = prune(expected))
	case Ident:
		if res, ok := e.res.(Res_Const); ok {
			if l.early do return 0, false
			b := res.binding
			if b.at_start != nil {
				if !types_equal(b.type, expected) do return 0, false
				name := l.gen.lets[b]
				if l.gen.ir_only != nil do name = lab_ir_global(b)
				if name == "" do return 0, false
				call := Lab_Call{instance = aprintf("fn_static_%s_%d", gf.fc.name, len(l.fn.calls)), result = .I64}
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
		if bound && l.fn.code[id].op == .Slot do return lab_add(l, {op = .Load, kind = .I64, a = id}), true
		if !bound && (lab_number_type(expected) || lab_kind(expected) == .I64) {
			// Some, Ok and loop bindings already have ordinary scalar IDs.
			id, bound = l.locals[local.binding]
			return id, bound && l.fn.code[id].kind == .I64
		}
		return id, bound
	case Try_Expr:
		if !l.early do return lab_result_try(l, v.value)
	case Index_Expr:
		if v.optional do return 0, false
		return lab_list_read(l, e, v.base, v.index)
	case Field_Expr:
		if l.early || field_optional(v) do return 0, false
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
			return lab_single_call(l, e, "neg", "-x0", {a}), true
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
		if !l.early && v.op == .Coalesce do return lab_result_default(l, v, .I64)
		if lab_f32_type(expected) {
			name, format := lab_float_arithmetic(v.op)
			if name == "" do return 0, false
			a := lab_number_operand(l, v.left, expected) or_return
			b := lab_number_operand(l, v.right, expected) or_return
			return lab_single_call(l, e, name, format, {a, b}), true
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
			if lab_narrow_int(expected) || lab_f32_type(expected) do return lab_extern_call(l, e, res)
			return 0, false
		}
		if res, ok := e.res.(Res_Call); ok && l.gen.ir_only != nil do lab_ir_callee(l, e, res)
		op := lab_call(l, e, false) or_return
		return lab_invoke(l, op), true
	}
	return 0, false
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
		if l.early do return 0, false
		id = lab_expr(l, arg) or_return
		from = .Decimal
	} else if lab_float_type(source) {
		if l.early do return 0, false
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
	// One checked cast per site, using the original location. Commit the C
	// expression only after the whole body succeeds, just like lab_math_call.
	name := aprintf("fn_convert_%s_%d", gf.fc.name, len(l.fn.calls))
	append(&l.conversions, Lab_Conversion{name, from, target, e.pos})
	call := Lab_Call{instance = name, symbol = name, result = .I64, params = slice.clone([]Lab_Kind{l.fn.code[id].kind}),
	                 takes = make([]bool, 1), args = slice.clone([]int{id})}
	if from == .Decimal do call.records = slice.clone([]string{"", lab_record_key(t_decimal)})
	return lab_text_call(l, e, call)
}
