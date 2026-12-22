package sloppy

import "core:slice"
import "core:strconv"
import "core:strings"

// v2 can transport a double's bits, but doesn't have floating registers
// or floating operations. Keep these bindings out of lab_expr and lab_kind:
// neither integer arithmetic nor an ordinary call to a C double ABI fits.
lab_float_type :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t != nil && (t.kind == .Prim && t.prim == .Float || t.kind == .Var && t.literal == .Float)
}

// The same without a one-value type where this build mixes in stock C's functions, which have their own ways with those.
lab_double_type :: proc(t: ^Type) -> bool {return lab_float_type(t) || ir_only_build && lab_float_word(t)}

lab_float_option :: proc(t: ^Type) -> bool {
	return lab_numeric_option(t) && lab_float_word(prune(t).args[0])
}

// A concrete Arithmetic argument can be a distinct double. Only a type
// without a rule needs no validation after every arithmetic operation.
lab_float_word :: proc(t: ^Type) -> bool {
	t := prune(t)
	if lab_float_type(t) do return true
	if t == nil || !is_one_value(t) || t.info.is_prelude || t.info.type_decl == nil || t.info.literal_checker != nil {
		return false
	}
	base := lab_wrapper_base(t)
	return base != nil && types_equal(base, t_float)
}

lab_float_list :: proc(t: ^Type) -> bool {
	return t != nil && t.kind == .Named && is_list(t.info) && len(t.args) == 1 && lab_float_word(t.args[0])
}

lab_float_checked :: proc(f: ^Fn_Info) -> bool {
	return f.library == "prelude" && f.owner != nil && f.owner.name == "float" && f.decl.body == nil &&
	       (f.name == "fixed" || f.name == "fromBits32" || f.name == "roundToInt")
}

// One typed import per primitive or distinct C literal. Keep the expressions
// with the lowerer until the whole function succeeds, never in the module.
lab_float_call :: proc(l: ^Lab_Lowering, pos: Pos, name, expr: string, kind: Lab_Kind, args: []int) -> int {
	if l.gen.ir_only == nil {
		l.float_ops[name] = len(args) == 2 && strings.contains(expr, "%s") ? aprintf(expr, "x0", "x1") : expr
	}
	call := Lab_Call{instance = name, symbol = name, result = kind, args = slice.clone(args),
	                 params = make([]Lab_Kind, len(args)), takes = make([]bool, len(args))}
	for &p in call.params do p = .I64
	append(&l.fn.calls, call)
	return lab_invoke(l, {op = .Call, kind = kind, a = len(l.fn.calls) - 1, line = int(pos.line)})
}

// A single operation rounds to float before its bits leave the bridge.
lab_single_call :: proc(l: ^Lab_Lowering, e: ^Expr, name, expr: string, args: []int, kind := Lab_Kind.I64) -> int {
	return lab_float_call(l, e.pos, aprintf("fn_f32_%s", strings.trim_prefix(name, "fn_f64_")), expr, kind, args)
}

lab_float_bridge :: proc(out: ^strings.Builder, call: Lab_Call, expr: string) {
	if strings.has_prefix(call.instance, "fn_f32_") {
		for _, i in call.params do sbprintf(out, "uint32_t b%d = (uint32_t)sl_a%d; float x%d; memcpy(&x%d, &b%d, sizeof(float)); ", i, i, i, i, i)
		if call.result == .Bool do sbprintf(out, "return %s; }}\n", expr)
		else do sbprintf(out, "float r = %s; uint32_t bits; memcpy(&bits, &r, sizeof bits); return bits; }}\n", expr)
		return
	}
	// Use ordinary double locals as in generated C. Operating on the
	// address-taken copies directly can change which NaN payload gcc keeps.
	if len(call.params) != 0 do strings.write_string(out, "double arg; ")
	for _, i in call.params do sbprintf(out, "memcpy(&arg, &sl_a%d, sizeof arg); double x%d = arg; ", i, i)
	if call.result == .Bool {
		sbprintf(out, "return %s; }}\n", expr)
	} else {
		sbprintf(out, "double r = %s; int64_t bits; memcpy(&bits, &r, sizeof bits); return bits; }}\n", expr)
	}
}

lab_float_digits :: proc(e: ^Expr, l: ^Lab_Lowering = nil) -> string {
	single := lab_f32_type(e.type) || l != nil && l.gen.ir_only != nil && lab_f32_type(lab_body_type(l, e))
	// A whole literal in T: Arithmetic takes the concrete operand's cast.
	if !single && !lab_float_type(e.type) && (l == nil || !lab_float_word(lab_body_type(l, e))) do return ""
	#partial switch v in e.v {
	case Float_Lit: return lab_float_literal(v.text, single)
	case Int_Lit: return lab_float_literal(v.text, single)
	case Unary:
		if v.op != .Neg do return ""
		if single && !lab_f32_type(v.value.type) && (l == nil || l.gen.ir_only == nil || !lab_f32_type(lab_body_type(l, v.value))) do return ""
		if !single && !lab_float_type(v.value.type) && (l == nil || !lab_float_word(lab_body_type(l, v.value))) do return ""
		// Like gen_unary, cast after negation here: -0 differs from -0.0.
		if lit, whole := v.value.v.(Int_Lit); whole do return lab_float_literal(lit.text, single, true)
		if lit, real := v.value.v.(Float_Lit); real {
			if l != nil && l.gen.ir_only != nil do return lab_float_literal(lit.text, single, true)
			return aprintf("(-%s)", lab_float_literal(lit.text, single))
		}
	}
	return ""
}

// Let the same C compiler round the original digits, including ties.
lab_float_constant :: proc(l: ^Lab_Lowering, pos: Pos, expr: string) -> int {
	name := aprintf("fn_f64_literal_%s", sha256_hex(transmute([]u8)expr))
	return lab_float_call(l, pos, name, expr, .I64, nil)
}

Lab_Float_Const :: struct {
	symbol: string,
	bits:   u64,
}

// Both operands of the division are exact binary64 integers. One division
// gives the rounded literal. Leave exponents, long literals, hexadecimal
// and arithmetic to C instead of using a second general decimal parser.
lab_native_float_literal :: proc(g: ^Gen, call: ^Lab_Call, expr: string) -> bool {
	if !lab_forward_native_supported() || call.deferred || call.no_release || call.result != .I64 ||
	   len(call.params) != 0 || len(call.args) != 0 || len(call.takes) != 0 || len(call.records) != 0 ||
	   !strings.has_prefix(call.instance, "fn_f64_literal_") ||
	   call.symbol != tprintf("lab_call_%s", call.instance) {
		return false
	}
	bits, ok := lab_float_bits(expr)
	if !ok {
		value: f64
		if value, ok = lab_float_worth(expr); !ok do return false
		bits = transmute(u64)value
	}
	append(&g.lab_floats, Lab_Float_Const{call.symbol, bits})
	return true
}

lab_float_bits :: proc(expr: string) -> (u64, bool) {
	digits, negate := "", false
	if strings.has_prefix(expr, "(-((double)") && strings.has_suffix(expr, "))") {
		digits, negate = expr[len("(-((double)"):len(expr)-2], true
	} else if strings.has_prefix(expr, "((double)") && strings.has_suffix(expr, ")") {
		digits = expr[len("((double)"):len(expr)-1]
	} else {
		return 0, false
	}
	return lab_decimal_bits(digits, negate)
}

lab_decimal_bits :: proc(digits: string, negate: bool) -> (u64, bool) {
	if digits == "" do return 0, false
	negative := digits[0] == '-'
	body := negative ? digits[1:] : digits
	if body == "" || len(body) > 16 do return 0, false
	dot := false
	n, scale := u64(0), u64(1)
	for c in body {
		if c == '.' && !dot {
			dot = true
			continue
		}
		if c < '0' || c > '9' do return 0, false
		n = n * 10 + u64(c-'0')
		if dot do scale *= 10
	}
	if n > 1<<53 || !dot && len(body) > 1 && body[0] == '0' do return 0, false
	value := f64(n) / f64(scale)
	// C's `(double)-0` negates an integer zero, which stays positive zero.
	bits := transmute(u64)value
	if negate != (negative && (dot || n != 0)) do bits ~= u64(1) << 63
	return bits, true
}

// A checked decimal token first rounds to double, even for a single.
// A whole token is cast directly, so keep the exact-in-double subset.
lab_ir_real :: proc(l: ^Lab_Lowering, digits: string, single: bool) -> (result: int, ok: bool) {
	bits: u64
	// A hex digit E is not an exponent. Cast the whole number directly
	// to the requested precision, including when the target is f32.
	if strings.has_prefix(digits, "0x") || strings.has_prefix(digits, "-0x") {
		negative := digits[0] == '-'
		n := lab_integer(negative ? digits[1:] : digits, negative) or_return
		if single do return lab_add(l, {op = .Const, kind = .I64, value = i64(transmute(u32)f32(n))}), true
		bits = transmute(u64)f64(n)
	} else if strings.index_any(digits, ".eE") >= 0 {
		value := strconv.parse_f64(digits) or_return
		bits = transmute(u64)value
	} else do bits = lab_decimal_bits(digits, false) or_return
	if single do bits = u64(transmute(u32)f32(transmute(f64)bits))
	return lab_add(l, {op = .Const, kind = .I64, value = transmute(i64)bits}), true
}

lab_float_value :: proc(l: ^Lab_Lowering, e: ^Expr) -> (result: int, success: bool) {
	defer if success && l.assert_values != nil do l.assert_values[e] = {-1, result}
	if e == nil do return 0, false
	t := lab_body_type(l, e)
	if !lab_float_word(t) do return 0, false
	if literal := lab_float_digits(e, l); literal != "" {
		if l.gen.ir_only != nil do return lab_ir_real(l, literal, false)
		return lab_float_constant(l, e.pos, literal), true
	}
	// A qualified constant such as math.PI has a package, not a
	// record, to the left of the dot. Only inline literal initializers.
	if ref, ok := e.res.(Res_Const); ok {
		// A C constant is the extern read of C's name at each use, as lab_global_literal has it.
		if b := ref.binding; b.at_start != nil && b.at_start.extern_const != nil {
			if l.early || b.at_start.value == nil || !types_equal(b.type, t) do return 0, false
			return lab_float_value(l, b.at_start.value)
		}
		if v := ref.binding.const_value; v != nil && ref.binding.at_start == nil {
			// A float type of one's own, as `let HALF = Ratio(0.5)`, is made again where it's read, as a float is.
			if l.gen.ir_only != nil && v != e && lab_float_word(v.type) do return lab_float_value(l, v)
			if literal := lab_float_digits(v); literal != "" && lab_float_type(v.type) {
				return lab_float_constant(l, e.pos, literal), true
			}
			// One worked out from others, as `1.0 / 0.0`, is worked out again here.
			#partial switch _ in v.v {
			case Binary, Ident, Field_Expr, Unary: if v != e && lab_float_type(v.type) do return lab_float_value(l, v)
			}
		}
		return 0, false
	}
	#partial switch v in e.v {
	case Index_Expr:
		if l.early || v.optional || !lab_float_list(lab_body_type(l, v.base)) do return 0, false
		return lab_list_read(l, e, v.base, v.index)
	case Try_Expr:
		if !l.early do return lab_result_try(l, v.value)
	case Match_Expr:
		return lab_match_value(l, v, .I64, result_type = t_float)
	case If_Expr:
		return lab_if_value(l, e, v, .I64, result_type = t_float)
	case Field_Expr:
		base := lab_body_type(l, v.base)
		if base == nil do return 0, false
		if !field_optional(v) && lab_float_word(base) && reads_held(base, v.name) do return lab_float_value(l, v.base)
		if !lab_float_word(t) do return 0, false
		if !lab_extern_struct(base) && base.kind == .Named && base.info.kind == .Record do return lab_option_field(l, e, v)
		if lab_atom_cell(base, l.private_owner) do return lab_option_field(l, e, v)
		if lab_union(base) do return lab_variant_field(l, e, v, base)
		if !l.early && base != nil && lab_heap_record(base) && c_struct_of(base) == nil do return lab_derived_projection(l, e, .I64)
		return lab_extern_float_field(l, e, v)
	case Call:
		if res, ok := e.res.(Res_Call); ok && lab_ir_expecting(l, res) do return lab_ir_expect(l, e, res)
		if res, ok := e.res.(Res_Call); ok && l.gen.ir_only != nil do lab_ir_callee(l, e, res)
		if res, ok := e.res.(Res_Value_Call); ok do return lab_indirect(l, e, v, res)
		if res, ok := e.res.(Res_Call); ok && res.f.decl != nil && res.f.decl.is_extern do return lab_extern_call(l, e, res)
		if !l.early {
			if site, ok := gf.fc.lab_dispatches[e]; ok do return lab_dispatch_call(l, e, site)
			if e in gf.fc.lab_calls {
				op := lab_call(l, e, false) or_return
				return lab_invoke(l, op), true
			}
		}
		if conv, ok := e.res.(Res_Conversion); ok && !l.early {
			if prune(t).kind == .Prim do return lab_number_conversion(l, e, v, conv)
			// As in gen_conversion, cast the signed value once before any
			// arithmetic. Unsigned 64-bit values require a different cast.
			if len(v.args) != 1 || call_made(v) != nil || v.asks do return 0, false
			// One with a rule asks it, unless it's been proved or isn't to be.
			if is_one_value(t) && rule_of(prune(t).info) != nil do return lab_wrapper(l, e, v, conv)
			if v.unchecked do return 0, false
			arg := v.args[0].value
			if is_one_value(t) && lab_float_type(lab_body_type(l, arg)) do return lab_float_value(l, arg)
			if lab_kind(lab_body_type(l, arg)) != .I64 do return 0, false
			id := lab_expr(l, arg) or_return
			return lab_option_call(l, e, "fn_float_from_int", {id}), true
		}
	case Ident:
		local, ok := e.res.(Res_Local)
		if !ok do return 0, false
		if local.binding != nil && local.binding.boxed {
			if _, lowered := l.box_locals[local.binding]; lowered {
				id, read := lab_box_get(l, e, local.binding)
				return id, read && l.fn.code[id].kind == .I64
			}
		}
		// An immutable list loop may lend its slot directly to a callback.
		// A comparison (as in List.min/max) needs the actual double bits.
		if slot, found := l.list_slots[local.binding]; found && types_equal(t, lab_binding_type(l, local.binding)) {
			// The slot is the loop's own position in the list it holds, so a release build reads it with no check (lab_list_walk_item).
			if ir_only_release && l.gen.ir_only != nil do return lab_list_walk_item(l, slot.key, .I64, t, slot.holder, slot.index, e.pos, false), true
			return lab_list_index(l, slot.key, .I64, t, slot.holder, slot.index, e.pos), true
		}
		id, bound := l.floats[local.binding]
		if !bound do return lab_deferred_word(l, e)
		if l.fn.code[id].op == .Slot do id = lab_add(l, {op = .Load, kind = .I64, a = id})
		return id, true
	case Unary:
		if v.op != .Neg do return 0, false
		a := lab_float_value(l, v.value) or_return
		return lab_float_rule(l, e, t, lab_float_call(l, e.pos, "fn_f64_neg", "-x0", .I64, {a}))
	case Binary:
		if !l.early && v.op == .Coalesce {
			if res, call := v.right.res.(Res_Call); call && res.f.pkg == c.prelude && res.f.owner == nil && res.f.name == "panic" {
				return lab_require_payload(l, v, res, t_float)
			}
			return lab_result_default(l, v, .I64)
		}
		name, format := lab_float_arithmetic(v.op)
		if name == "" do return 0, false
		// C folds an operation on two literals, but writes a temporary for
		// its result. Preserve that boundary (e.g. clang's sign for 0.0/0.0).
		if x := lab_float_digits(v.left, l); l.gen.ir_only == nil && x != "" {
			if y := lab_float_digits(v.right, l); y != "" {
				return lab_float_constant(l, e.pos, aprintf(format, x, y)), true
			}
		}
		a := lab_float_value(l, v.left) or_return
		b := lab_float_value(l, v.right) or_return
		return lab_float_rule(l, e, t, lab_float_call(l, e.pos, name, format, .I64, {a, b}))
	}
	return 0, false
}

// A one-value float type with a rule, as `type Ratio(float): Arithmetic where ...`: what arithmetic makes of one is asked, as a ruled int's is.
lab_float_ruled :: proc(t: ^Type) -> bool {
	t := prune(t)
	return lab_float_word(t) && !lab_float_type(t) && rule_of(t.info) != nil
}

// What arithmetic made of a ruled float type, asked its rule, which panics where it's broken: see `lab_number_rule`.
lab_float_rule :: proc(l: ^Lab_Lowering, e: ^Expr, t: ^Type, value: int) -> (result: int, success: bool) {
	if !lab_float_ruled(t) || e.rule_proved || gf.in_decoder do return value, true
	if l.gen.ir_only == nil do return 0, false
	return lab_ir_check_value(l, e, prune(t), value)
}

lab_float_arithmetic :: proc(op: Binary_Op) -> (name, format: string) {
	#partial switch op {
	case .Add: return "fn_f64_add", "%s + %s"
	case .Sub: return "fn_f64_sub", "%s - %s"
	case .Mul: return "fn_f64_mul", "%s * %s"
	case .Div: return "fn_f64_div", "%s / %s"
	case .Rem: return "fn_f64_rem", "fmod(%s, %s)"
	}
	return "", ""
}

lab_float_compare :: proc(l: ^Lab_Lowering, e: ^Expr, v: Binary) -> (result: int, success: bool) {
	name, expr: string
	#partial switch v.op {
	case .Eq: name, expr = "fn_f64_eq", "x0 == x1"
	case .Ne: name, expr = "fn_f64_ne", "x0 != x1"
	case .Lt: name, expr = "fn_f64_lt", "x0 < x1"
	case .Le: name, expr = "fn_f64_le", "x0 <= x1"
	case .Gt: name, expr = "fn_f64_gt", "x0 > x1"
	case .Ge: name, expr = "fn_f64_ge", "x0 >= x1"
	case: return 0, false
	}
	if t := lab_body_type(l, v.left); lab_f32_type(t) {
		a := lab_number_value(l, v.left, t) or_return
		b := lab_number_value(l, v.right, t) or_return
		return lab_single_call(l, e, name, expr, {a, b}, .Bool), true
	}
	a := lab_float_value(l, v.left) or_return
	b := lab_float_value(l, v.right) or_return
	return lab_float_call(l, e.pos, name, expr, .Bool, {a, b}), true
}

lab_float_assign :: proc(l: ^Lab_Lowering, v: Assign_Stmt, slot: int, t: ^Type) -> bool {
	if l.fn.code[slot].op != .Slot do return false
	value, ok := lab_float_value(l, v.value)
	if !ok do return false
	if v.op != .Set {
		old := lab_add(l, {op = .Load, kind = .I64, a = slot})
		value = lab_updated(l, v, t, old, value) or_return
	}
	lab_add(l, {op = .Store, a = slot, b = value})
	lab_end_expr(l)
	return true
}
