package sloppy

import "core:slice"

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
	       len(t.args) == 0 && is_decimal(t.info.base) && (says_arithmetic(t.info) || lab_marshal_only(t.info))
}

lab_decimal_builtin :: proc(f: ^Fn_Info) -> bool {
	if f.owner != t_decimal.info || !is_decimal_pkg(f.pkg) || f.decl.body != nil do return false
	switch f.name {
	case "$read", "fromFloat", "round", "movePoint", "divide", "normalized", "abs": return true
	}
	return false
}

Lab_Decimal :: struct {
	name, kind, expr, digits: string,
	negative, divide: bool,
	op: Binary_Op,
	pos: Pos,
	operands: int,
}

// The IR owns the operands through the checked call and its unwind guard.
// The primitive borrows them (own = 0) and returns an independent value.
lab_decimal_call :: proc(l: ^Lab_Lowering, e: ^Expr, site: Lab_Decimal, args: []int, kind := "obj") -> int {
	site := site
	site.name = aprintf("fn_decimal_%s_%d", l.gen.fc.name, len(l.fn.calls))
	site.pos, site.kind = e.pos, kind
	key := lab_record_key(t_decimal)
	call := Lab_Call{instance = site.name, result = kind, args = slice.clone(args), records = make([]string, len(args)+1),
	                 params = make([]string, len(args)), takes = make([]bool, len(args))}
	if kind == "obj" do call.records[0] = key
	for id, i in args {
		call.params[i] = l.fn.code[id].kind
		if call.params[i] == "obj" {
			call.records[i+1] = key
			site.operands += 1
		}
	}
	append(&l.decimals, site)
	return lab_text_call(l, e, call)
}

// A ruled Decimal wrapper checks the result of every operation that makes
// one. Codegen recorded the rule site on the checked expression tree.
lab_decimal_rule :: proc(l: ^Lab_Lowering, e: ^Expr, t: ^Type, value: int, skip := false) -> (int, bool) {
	if l.early do return value, true
	t := prune(t)
	if skip || e == nil || t.kind != .Named || t.info == nil || rule_of(t.info) == nil || e.rule_proved {
		return value, true
	}
	if l.gen.fc.lab_rules[e].instance == nil do return value, true
	return lab_check_rule(l, e, t, value)
}

lab_decimal_operand :: proc(l: ^Lab_Lowering, e: ^Expr) -> (result: int, success: bool) {
	t := lab_body_type(l, e)
	if lab_decimal_type(t) do return lab_expr(l, e)
	id: int
	if lab_kind(t) == "i64" {
		id = lab_expr(l, e) or_return
	} else {
		if t.kind != .Prim || !is_int_prim(t.prim) do return 0, false
		id = lab_number_value(l, e, t) or_return
	}
	expr := lab_u64_type(t) ? "sl_dec_from_uint((uint64_t)sl_a0)" : "sl_dec_from_int(sl_a0)"
	return lab_decimal_call(l, e, {expr = expr}, {id}), true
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

lab_decimal_binary :: proc(l: ^Lab_Lowering, e: ^Expr, v: Binary, kind: string) -> (result: int, success: bool) {
	a := lab_decimal_operand(l, v.left) or_return
	b := lab_decimal_rhs(l, v.op, v.right) or_return
	site := Lab_Decimal{op = v.op}
	#partial switch v.op {
	case .Add, .Sub, .Mul, .Div, .Rem:
	case .Eq: site.expr = "sl_dec_eq(x0, x1)"
	case .Ne: site.expr = "!sl_dec_eq(x0, x1)"
	case .Lt: site.expr = "sl_dec_cmp(x0, x1) < 0"
	case .Le: site.expr = "sl_dec_cmp(x0, x1) <= 0"
	case .Gt: site.expr = "sl_dec_cmp(x0, x1) > 0"
	case .Ge: site.expr = "sl_dec_cmp(x0, x1) >= 0"
	case: return 0, false
	}
	value := lab_decimal_call(l, e, site, {a, b}, kind)
	if kind == "obj" {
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
		if l.fn.code[id].kind == "obj_slot" do return lab_local_read(l, id, "obj"), true
		return id, l.fn.code[id].kind == "obj"
	case Index_Expr:
		if !v.optional do return lab_list_read(l, e, v.base, v.index)
	case Field_Expr:
		if base := lab_body_type(l, v.base); !field_optional(v) && lab_decimal_type(base) && reads_held(base, v.name) do return lab_expr(l, v.base)
		if !field_optional(v) do return lab_option_field(l, e, v)
	case Unary:
		if v.op != .Neg || !types_equal(t, lab_body_type(l, v.value)) do return 0, false
		id := lab_expr(l, v.value) or_return
		value := lab_decimal_call(l, e, {expr = "sl_dec_neg(x0)"}, {id})
		return lab_decimal_rule(l, e, t, value)
	case Binary:
		if v.op == .Coalesce do return lab_result_default(l, v, "obj")
		return lab_decimal_binary(l, e, v, "obj")
	case Try_Expr: return lab_result_try(l, v.value)
	case If_Expr: return lab_if_value(l, e, v, "obj")
	case Match_Expr: return lab_match_value(l, v, "obj")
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
	test :: proc(l: ^Lab_Lowering, subject, base: int, e: ^Expr, expr: string) -> bool {
		if !is_decimal(lab_body_type(l, e)) do return false
		start := len(l.temps)
		bound, ok := lab_expr(l, e)
		if !ok do return false
		hit := lab_decimal_call(l, e, {expr = expr}, {subject, bound}, "bool")
		lab_release(l, l.temps[start:])
		resize(&l.temps, start)
		lab_clause_test(l, base, hit, true)
		return true
	}
	#partial switch v in p.v {
	case Pat_Lit: return test(l, subject, base, v.value, "sl_dec_eq(x0, x1)")
	case Pat_Range:
		return test(l, subject, base, v.from, "sl_dec_cmp(x0, x1) >= 0") && test(l, subject, base, v.to, "sl_dec_cmp(x0, x1) <= 0")
	}
	return false
}

lab_decimal_assign :: proc(l: ^Lab_Lowering, v: Assign_Stmt, slot: int, t: ^Type) -> bool {
	if l.fn.code[slot].kind != "obj_slot" || len(l.defers) != 0 do return false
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
	old := lab_local_read(l, slot, "obj")
	value, valid := lab_decimal_rule(l, v.target, t, lab_decimal_call(l, v.target, {op = op}, {old, rhs}))
	if !valid do return false
	lab_take(l, value)
	displaced := lab_add(l, {op = "load", kind = "obj", a = slot})
	lab_add(l, {op = "store", a = slot, b = value})
	lab_add(l, {op = "release", a = displaced})
	lab_end_expr(l)
	return true
}
