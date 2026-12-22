package sloppy

import "core:slice"
import "core:strings"

// SlDecimal is two words even when its digits fit inline. Use the ordinary
// held box at every IR boundary, never a pointer into a temporary or a
// double approximation.
// Plain amounts share the layout, but a ruled type has to run its
// predicate after arithmetic as well as construction.
lab_decimal_type :: proc(t: ^Type) -> bool {
	t := prune(t)
	if is_decimal(t) do return true
	return t != nil && is_one_value(t) && !t.info.is_opaque && !t.info.is_mutable &&
	       t.info.type_decl != nil && t.info.literal_checker == nil &&
	       len(t.args) == 0 && is_decimal(t.info.base) && (ir_only_build || says_arithmetic(t.info) || lab_marshal_only(t.info))
}

lab_decimal_builtin :: proc(f: ^Fn_Info) -> bool {
	if f.owner != t_decimal.info || !is_decimal_pkg(f.pkg) || f.decl.body != nil do return false
	switch f.name {
	case "$read", "fromFloat", "round", "movePoint", "divide", "normalized", "abs": return true
	}
	return false
}

Lab_Decimal :: struct {
	name: string,
	kind: Lab_Kind,
	expr, digits: string,
	action: enum {Binary, Int, Uint, Neg, Scale, Sign, Abs, Normalized, MovePoint, Round},
	negative, divide: bool,
	op: Binary_Op,
	pos: Pos,
	operands: int,
}

// The IR owns the operands through the checked call and its unwind guard.
// The primitive borrows them (own = 0) and returns an independent value.
lab_decimal_call :: proc(l: ^Lab_Lowering, e: ^Expr, site: Lab_Decimal, args: []int, kind := Lab_Kind.Obj) -> int {
	site := site
	site.name = aprintf("fn_decimal_%s_%d", gf.fc.name, len(l.fn.calls))
	site.pos, site.kind = e.pos, kind
	key := lab_record_key(t_decimal)
	call := Lab_Call{instance = site.name, result = kind, args = slice.clone(args), records = make([]string, len(args)+1),
	                 params = make([]Lab_Kind, len(args)), takes = make([]bool, len(args))}
	if kind == .Obj do call.records[0] = key
	for id, i in args {
		call.params[i] = l.fn.code[id].kind
		if call.params[i] == .Obj {
			call.records[i+1] = key
			site.operands += 1
		}
	}
	append(&l.decimals, site)
	return lab_text_call(l, e, call)
}

lab_ir_decimal_literal :: proc(text: string, negative: bool) -> (Lab_Const, bool) {
	coef, scale, why, big := decimal_literal(text)
	if big || why != "" do return {}, false
	hi := u64(coef >> 64) | u64(scale) << 49 | (negative && coef != 0 ? 1 << 63 : 0)
	return {kind = .Decimal, word = i64(coef), high = i64(hi)}, true
}

// Feed the fixed runtime entries addresses of the two-word payloads. Only
// the result gets a new owner; the caller keeps both operands alive.
lab_ir_decimal :: proc(g: ^Gen, call: ^Lab_Call, site: Lab_Decimal, at: string) -> ^Lab_Function {
	c: Lab_Con
	if site.expr != "" || !lab_con_adapter(&c, g, call) do return nil
	args: [2]int
	for i in 0..<site.operands {
		args[i] = lab_mem_op(&c.b, .Offset, .Obj, i, lab_mem_const(&c.b, 16), 1)
	}
	a, b := args[0], args[1]
	if site.kind == .Bool {
		cmp := lab_con_words(&c, "sl_ir_dec_cmp", {a, b}, .I64)
		zero := lab_mem_const(&c.b, 0)
		test: int
		#partial switch site.op {
		case .Eq, .Ne: test = lab_con_is(&c, cmp, 0)
		case .Lt: test = lab_mem_op(&c.b, .Lt, .Bool, cmp, zero)
		case .Le: test = lab_mem_op(&c.b, .Ge, .Bool, zero, cmp)
		case .Gt: test = lab_mem_op(&c.b, .Lt, .Bool, zero, cmp)
		case .Ge: test = lab_mem_op(&c.b, .Ge, .Bool, cmp, zero)
		case: return nil
		}
		one := lab_mem_const(&c.b, 1)
		if site.op == .Ne do one, zero = zero, one
		lab_mem_op(&c.b, .Return, a = lab_con_pick(&c, test, one, zero))
		return lab_con_end(&c)
	}
	if site.kind == .I64 {
		fn := site.action == .Scale ? "sl_ir_dec_scale" : "sl_ir_dec_sign"
		lab_mem_op(&c.b, .Return, a = lab_con_words(&c, fn, {a}, .I64))
		return lab_con_end(&c)
	}
	out := lab_con_zeros(&c, lab_ir_layout(g, t_decimal))
	switch site.action {
	case .Int, .Uint: lab_con_words(&c, site.action == .Int ? "sl_ir_dec_int" : "sl_ir_dec_uint", {out.room, 0})
	case .Neg: lab_con_words(&c, "sl_ir_dec_neg", {out.room, a})
	case .Abs: lab_con_words(&c, "sl_ir_dec_abs", {out.room, a})
	case .Normalized: lab_con_words(&c, "sl_ir_dec_normalized", {out.room, a})
	case .MovePoint: lab_con_words(&c, "sl_ir_dec_move_point", {out.room, a, 1, lab_con_location(&c, at)})
	case .Round: lab_con_words(&c, "sl_ir_dec_round", {out.room, a, 1, 2, lab_con_location(&c, at)})
	case .Scale, .Sign: return nil
	case .Binary:
		if site.digits != "" {
			if lit, inline := lab_ir_decimal_literal(site.digits, site.negative); inline {
				lab_mem_op(&c.b, .Write, .Void, out.room, lab_mem_op(&c.b, .Const, .I64, value = lit.word), 0, 8)
				lab_mem_op(&c.b, .Write, .Void, out.room, lab_mem_op(&c.b, .Const, .I64, value = lit.high), 8, 8)
			} else {
				text, _ := strings.remove_all(site.digits, "_", context.temp_allocator)
				if site.negative do text = aprintf("-%s", text)
				lab_con_words(&c, "sl_ir_dec_literal", {out.room, lab_con_location(&c, text), lab_con_location(&c, at)})
			}
		} else if site.divide {
			lab_con_words(&c, "sl_ir_dec_divide", {out.room, a, b, 2, 3, lab_con_location(&c, at)})
		} else {
			fn: string
			#partial switch site.op {
			case .Add: fn = "sl_ir_dec_add"
			case .Sub: fn = "sl_ir_dec_sub"
			case .Mul, .Div: fn = "sl_ir_dec_mul" // exact division uses the reciprocal
			case .Rem: fn = "sl_ir_dec_rem"
			case: return nil
			}
			lab_con_words(&c, fn, {out.room, a, b, lab_con_location(&c, at)})
		}
	}
	lab_con_give_ir(&c, out, .Held)
	return lab_con_end(&c)
}

// A ruled Decimal wrapper checks the result of every operation that makes
// one. Codegen recorded the rule site on the checked expression tree.
lab_decimal_rule :: proc(l: ^Lab_Lowering, e: ^Expr, t: ^Type, value: int, skip := false) -> (int, bool) {
	if l.early do return value, true
	t := prune(t)
	// A generated decoder asks the rule itself, and says a field is wrong rather than panicking, as lab_wrapper's do.
	if skip || e == nil || t.kind != .Named || t.info == nil || rule_of(t.info) == nil || e.rule_proved || gf.in_decoder {
		return value, true
	}
	if l.gen.ir_only != nil do return lab_ir_check_value(l, e, t, value)
	if gf.fc.lab_rules[e].instance == nil do return value, true
	return lab_check_rule(l, e, t, value)
}

lab_decimal_operand :: proc(l: ^Lab_Lowering, e: ^Expr) -> (result: int, success: bool) {
	t := lab_body_type(l, e)
	if lab_decimal_type(t) do return lab_expr(l, e)
	id: int
	if lab_kind(t) == .I64 {
		id = lab_expr(l, e) or_return
	} else {
		if t.kind != .Prim || !is_int_prim(t.prim) do return 0, false
		id = lab_number_value(l, e, t) or_return
	}
	return lab_decimal_call(l, e, {action = lab_u64_type(t) ? .Uint : .Int}, {id}), true
}

// A direct / has already been rewritten. In a concrete Arithmetic
// instance the checker instead left the original divisor in the tree.
lab_decimal_rhs :: proc(l: ^Lab_Lowering, op: Binary_Op, e: ^Expr) -> (int, bool) {
	if op == .Div {
		if reciprocal, negative, exact := exact_divisor(e); exact {
			return lab_decimal_call(l, e, {digits = reciprocal, negative = negative}, nil), true
		}
	}
	return lab_decimal_operand(l, e)
}

lab_decimal_binary :: proc(l: ^Lab_Lowering, e: ^Expr, v: Binary, kind: Lab_Kind) -> (result: int, success: bool) {
	a := lab_decimal_operand(l, v.left) or_return
	b := lab_decimal_rhs(l, v.op, v.right) or_return
	site := Lab_Decimal{op = v.op}
	#partial switch v.op {
	case .Add, .Sub, .Mul, .Div, .Rem, .Eq, .Ne, .Lt, .Le, .Gt, .Ge:
	case: return 0, false
	}
	value := lab_decimal_call(l, e, site, {a, b}, kind)
	if kind == .Obj {
		t := lab_body_type(l, e)
		return lab_decimal_rule(l, e, t, value)
	}
	return value, true
}

lab_decimal_value :: proc(l: ^Lab_Lowering, e: ^Expr) -> (result: int, success: bool) {
	t := lab_body_type(l, e)
	if res, ok := e.res.(Res_Const); ok {
		b := res.binding
		if !types_equal(b.type, t) do return 0, false
		if l.gen.ir_only != nil && b.at_start != nil do return lab_global_literal(l, e, b, .Obj)
		// The ordinary walk has already recorded the dependency. Both
		// constant data and completed startup lets are immortal.
		name := l.gen.constants[b]
		if b.at_start != nil {
			if b.at_start.extern_const != nil do return 0, false
			name = l.gen.lets[b]
		}
		if name != "" do return lab_decimal_call(l, e, {expr = name}, nil), true
		if b.at_start != nil || b.const_value == nil || !is_decimal(b.const_value.type) do return 0, false
		#partial switch _ in b.const_value.v {
		case Int_Lit, Float_Lit, Unary: return lab_decimal_value(l, b.const_value)
		}
		return 0, false
	}
	// A Decimal from `$asSame` of another type is never made: the call panics. It's a box, as a Decimal is.
	if res, ok := e.res.(Res_Call); ok && lab_same_panic_call(l, e, res) && !lab_same_cast(l, e, res) do return lab_same_panic(l, e, res, .Obj, t)
	#partial switch v in e.v {
	case Int_Lit:
		value := lab_decimal_call(l, e, {digits = v.text}, nil)
		return lab_decimal_rule(l, e, t, value)
	case Float_Lit:
		value := lab_decimal_call(l, e, {digits = v.text}, nil)
		return lab_decimal_rule(l, e, t, value)
	case Ident:
		local, ok := e.res.(Res_Local)
		if !ok || local.binding.boxed do return 0, false
		id, found := l.locals[local.binding]
		if !found do return 0, false
		bt := lab_binding_type(l, local.binding)
		if !types_equal(t, bt) {
			// Inside a one-value type's own rule, `self` is read as what it
			// holds while the binding still has the wrapper's representation.
			if !(is_decimal(t) && lab_decimal_type(bt) && types_equal(lab_wrapper_base(bt), t)) do return 0, false
		}
		if l.fn.code[id].kind == .Obj_Slot do return lab_local_read(l, id, .Obj), true
		return id, l.fn.code[id].kind == .Obj
	case Index_Expr:
		if !v.optional do return lab_list_read(l, e, v.base, v.index)
	case Field_Expr:
		if base := lab_body_type(l, v.base); !field_optional(v) && lab_decimal_type(base) && reads_held(base, v.name) do return lab_expr(l, v.base)
		if !field_optional(v) do return lab_option_field(l, e, v)
	case Unary:
		if v.op != .Neg || !types_equal(t, lab_body_type(l, v.value)) do return 0, false
		id := lab_expr(l, v.value) or_return
		value := lab_decimal_call(l, e, {action = .Neg}, {id})
		return lab_decimal_rule(l, e, t, value)
	case Binary:
		if v.op == .Coalesce do return lab_result_default(l, v, .Obj)
		return lab_decimal_binary(l, e, v, .Obj)
	case Try_Expr: return lab_result_try(l, v.value)
	case If_Expr: return lab_if_value(l, e, v, .Obj)
	case Match_Expr: return lab_match_value(l, v, .Obj)
	case Call:
		if res, ok := e.res.(Res_Call); ok && lab_expected_rule(l, res, t) {
			return lab_ruled_value(l, res.receiver)
		}
		if conv, ok := e.res.(Res_Conversion); ok {
			if conv.info != t.info || call_made(v) != nil || v.asks || len(v.args) != 1 do return 0, false
			if !lab_decimal_type(t) && !lab_decimal_type(lab_body_type(l, v.args[0].value)) do return 0, false
			id := lab_decimal_operand(l, v.args[0].value) or_return
			return lab_decimal_rule(l, e, t, id, v.unchecked)
		}
		if res, ok := e.res.(Res_Value_Call); ok do return lab_indirect(l, e, v, res)
		if res, ok := e.res.(Res_Call); ok && l.gen.ir_only != nil && lab_decimal_builtin(res.f) && res.receiver != nil && res.f.name != "divide" {
			a := lab_expr(l, res.receiver) or_return
			switch res.f.name {
			case "abs": return lab_decimal_call(l, e, {action = .Abs}, {a}), true
			case "normalized": return lab_decimal_call(l, e, {action = .Normalized}, {a}), true
			case "movePoint":
				places := lab_expr(l, res.slots[0]) or_return
				return lab_decimal_call(l, e, {action = .MovePoint}, {a, places}), true
			case "round":
				scale := lab_expr(l, res.slots[0]) or_return
				mode := lab_tag(l, res.slots[1]) or_return
				return lab_decimal_call(l, e, {action = .Round}, {a, scale, mode}), true
			}
			return 0, false
		}
		if res, ok := e.res.(Res_Call); ok && lab_decimal_builtin(res.f) && res.f.name == "divide" {
			// The only operation of the builtin on Decimal | int is the
			// same exact promotion used by mixed arithmetic.
			if len(res.slots) != 3 || res.receiver == nil || res.slots[0] == nil || res.slots[1] == nil ||
			   res.slots[2] == nil || !lab_enum(lab_body_type(l, res.slots[2])) {
				return 0, false
			}
			a := lab_expr(l, res.receiver) or_return
			b := lab_decimal_operand(l, res.slots[0]) or_return
			scale := lab_expr(l, res.slots[1]) or_return
			mode := lab_tag(l, res.slots[2]) or_return
			return lab_decimal_call(l, e, {op = .Div, divide = true}, {a, b, scale, mode}), true
		}
		op := lab_call(l, e, false) or_return
		return lab_invoke(l, op), true
	}
	return 0, false
}

// Like pattern_test, compare the exact numbers, not their scales or the
// addresses of their digit buffers. Release only the bound here: a nested
// pattern can still need its parent and earlier bindings on the hit edge.
lab_decimal_test :: proc(l: ^Lab_Lowering, subject: int, p: ^Pattern, base: int) -> bool {
	test :: proc(l: ^Lab_Lowering, subject, base: int, e: ^Expr, op: Binary_Op) -> bool {
		if !is_decimal(lab_body_type(l, e)) do return false
		start := len(l.temps)
		bound, ok := lab_expr(l, e)
		if !ok do return false
		hit := lab_decimal_call(l, e, {op = op}, {subject, bound}, .Bool)
		lab_release(l, l.temps[start:])
		resize(&l.temps, start)
		lab_clause_test(l, base, hit, true)
		return true
	}
	#partial switch v in p.v {
	case Pat_Lit: return test(l, subject, base, v.value, .Eq)
	case Pat_Range:
		return test(l, subject, base, v.from, .Ge) && test(l, subject, base, v.to, .Le)
	}
	return false
}

lab_decimal_assign :: proc(l: ^Lab_Lowering, v: Assign_Stmt, slot: int, t: ^Type) -> bool {
	if l.fn.code[slot].kind != .Obj_Slot || len(l.defers) != 0 do return false
	op: Binary_Op
	#partial switch v.op {
	case .Add: op = .Add
	case .Sub: op = .Sub
	case .Mul: op = .Mul
	case .Div: op = .Div
	case .Rem: op = .Rem
	case: return false
	}
	// Evaluate the RHS first, as in emit_assign. Keep the old owner in
	// the slot across the guard, then drop it after installing the result.
	rhs, ok := lab_decimal_rhs(l, op, v.value)
	if !ok do return false
	old := lab_local_read(l, slot, .Obj)
	value, valid := lab_decimal_rule(l, v.target, t, lab_decimal_call(l, v.target, {op = op}, {old, rhs}))
	if !valid do return false
	lab_take(l, value)
	displaced := lab_add(l, {op = .Load, kind = .Obj, a = slot})
	lab_add(l, {op = .Store, a = slot, b = value})
	lab_add(l, {op = .Release, a = displaced})
	lab_end_expr(l)
	return true
}
