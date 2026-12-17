package sloppy

import "core:strings"

// A Char fits in an IR word, but isn't an int. Keep it out of lab_kind:
// in particular a Char field or list element occupies only four bytes in C.
lab_char_type :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t != nil && t.kind == .Prim && t.prim == .Char
}

lab_char_option :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t != nil && t.kind == .Named && t.info == option_info && lab_char_type(t.args[0])
}

// Only cross the call boundary with these concrete prelude instances.
// Their generic bodies and the lambda entries keep their ordinary C ABI.
lab_char_callee :: proc(inst: ^Instance) -> bool {
	f := inst.f
	if f.library == "prelude" && !f.has_self && f.owner != nil && f.owner.name == "Char" && f.name == "fromCode" do return true
	if f.library != "prelude" || !f.has_self || len(inst.params) == 0 do return false
	self := inst.params[0]
	if lab_char_type(self) do return f.name == "code" || f.name == "$unicode" || f.name == "$unicodeCase" || f.name == "isWhitespace"
	if lab_kind(self) == "str" do return f.name == "checkOffset"
	if f.name == "join" && lab_mutlist(self) do return lab_kind(self.args[0]) == "str" || lab_char_type(self.args[0])
	return f.owner == list_info && lab_char_type(self.args[0]) && f.name == "slice"
}

lab_char_value :: proc(l: ^Lab_Lowering, e: ^Expr) -> (result: int, success: bool) {
	defer if success && l.assert_values != nil do l.assert_values[e] = {-1, result}
	if e == nil || !lab_char_type(lab_body_type(l, e)) do return 0, false
	if lit, ok := e.v.(Char_Lit); ok {
		return lab_add(l, {op = "const", kind = "i64", value = i64(lit.value)}), true
	}
	if res, ok := e.res.(Res_Const); ok {
		b := res.binding
		if b.at_start != nil || b.const_value == nil || !types_equal(b.type, lab_body_type(l, e)) ||
		   !lab_char_type(b.const_value.type) {
			return 0, false
		}
		return lab_char_value(l, b.const_value)
	}
	if v, ok := e.v.(If_Expr); ok do return lab_if_value(l, e, v, "i64", result_type = lab_body_type(l, e))
	if v, ok := e.v.(Match_Expr); ok do return lab_match_value(l, v, "i64", result_type = lab_body_type(l, e))
	if v, ok := e.v.(Binary); ok {
		if l.early || v.op != .Coalesce do return 0, false
		if lab_option_type(lab_body_type(l, v.left)) do return lab_coalesce(l, v)
		return lab_result_default(l, v, "i64")
	}
	if field, ok := e.v.(Field_Expr); ok {
		base := lab_body_type(l, field.base)
		if l.gen.ir_only != nil && lab_heap_record(base) && !field_optional(field) && !chain_is_optional(field.base) {
			return lab_field(l, e, field, "i64")
		}
		return lab_variant_field(l, e, field, base)
	}
	if v, ok := e.v.(Index_Expr); ok && !v.optional {
		return lab_list_read(l, e, v.base, v.index)
	}
	if res, ok := e.res.(Res_Value_Call); ok {
		if v, call := e.v.(Call); call do return lab_indirect(l, e, v, res)
	}
	if res, ok := e.res.(Res_Call); ok && !l.early {
		if lab_ir_expecting(l, res) do return lab_ir_expect(l, e, res)
		if lab_text_method(res) && res.f.name == "charAt" && len(res.slots) == 1 {
			text := lab_expr(l, res.receiver) or_return
			at := lab_expr(l, res.slots[0]) or_return
			name := aprintf("fn_char_at_%s_%d", l.gen.fc.name, len(l.fn.calls))
			return lab_option_call(l, e, name, {text, at}), true
		}
		if l.gen.ir_only != nil do lab_ir_callee(l, e, res)
		op := lab_call(l, e, false) or_return
		return lab_invoke(l, op), true
	}
	local, ok := e.res.(Res_Local)
	if !ok do return 0, false
	if local.binding != nil && local.binding.boxed {
		if _, lowered := l.box_locals[local.binding]; lowered {
			id, read := lab_box_get(l, e, local.binding)
			return id, read && l.fn.code[id].kind == "i64"
		}
	}
	id, bound := l.chars[local.binding]
	if bound && l.fn.code[id].op == "slot" do id = lab_add(l, {op = "load", kind = "i64", a = id})
	return id, bound
}

lab_char_bridge :: proc(out: ^strings.Builder, fn: Lab_Function, site: int) -> bool {
	if !strings.has_prefix(fn.calls[site].instance, "fn_char_at_") do return false
	lab_set_location(out, fn, site)
	strings.write_string(out, "return sl_string_char_at(sl_a0, sl_a1); }\n")
	return true
}

lab_char_compare :: proc(l: ^Lab_Lowering, v: Binary) -> (result: int, success: bool) {
	op: string
	#partial switch v.op {
	case .Eq: op = "eq"
	case .Ne: op = "ne"
	case .Lt: op = "lt"
	case .Le: op = "le"
	case .Gt: op = "gt"
	case .Ge: op = "ge"
	case: return 0, false
	}
	a := lab_char_value(l, v.left) or_return
	b := lab_char_value(l, v.right) or_return
	return lab_add(l, {op = op, kind = "bool", a = a, b = b}), true
}

// Fuse only the prelude's default-start chars(). An explicit from: must
// still run checkOffset, which panics rather than returning an empty walk.
lab_for_chars :: proc(l: ^Lab_Lowering, s: ^Stmt, v: For_Stmt) -> bool {
	if l.early || for_is_inline(v) || for_table(v) != nil do return false
	e := v.iterable
	t := prune(e.type)
	if t.kind != .Named || t.info != chars_info do return false
	b := c.bindings[s]
	if b == nil || b.boxed || b.is_var || !lab_char_type(b.type) do return false

	// Hold the text once across all backedges, including when the receiver
	// is a temporary. Break and exhaustion share the release below.
	zero := lab_add(l, {op = "const", kind = "i64"})
	text, first := 0, zero
	if res, ok := e.res.(Res_Call); ok && lab_text_method(res) && res.f.name == "chars" && len(res.slots) == 1 && res.slots[0] == nil {
		value, valid := lab_expr(l, res.receiver)
		if !valid do return false
		text = value
	} else {
		chars, valid := lab_expr(l, e)
		if !valid do return false
		key := lab_record_key(t)
		text = lab_project(l, chars, {owner = key, member = lab_member("text"), result = "str"})
		first = lab_project(l, chars, {owner = key, member = lab_member("from"), result = "i64"})
	}
	lab_take(l, text)
	append(&l.owned, text)
	lab_end_expr(l)
	offset := lab_add(l, {op = "slot", kind = "slot", a = first})
	loop := Lab_Loop{head = lab_add(l, {op = "loop"}), owned = len(l.owned), pending = len(l.defers)}
	at := lab_add(l, {op = "load", kind = "i64", a = offset})
	ch := lab_option_call(l, e, "fn_peek_char", {text, at})
	done := lab_add(l, {op = "lt", kind = "bool", a = ch, b = zero})
	lab_add(l, {op = "when", a = done, target = -1})
	l.chars[b] = ch
	if for_index_name(v) != "" {
		index := c.bindings[rawptr(uintptr(s) + 2)]
		if index == nil || index.boxed || index.is_var || lab_kind(index.type) != "i64" do return false
		l.locals[index] = at
	}
	// The index binding sees the current byte offset. Advance the slot
	// before the body so continue goes straight to the next character.
	width := lab_option_call(l, e, "fn_char_width", {ch})
	next := lab_add(l, {op = "add", kind = "i64", a = at, b = width, line = int(e.pos.line)})
	lab_add(l, {op = "store", a = offset, b = next})
	if !lab_loop_body(l, &loop, v.body) do return false
	text_owner := pop(&l.owned)
	if text_owner >= 0 do lab_add(l, {op = "release", a = text_owner})
	return true
}
