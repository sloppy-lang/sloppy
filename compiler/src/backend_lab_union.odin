package sloppy

import "core:strings"

// A heap union has one layout key regardless of its active variant. Don't
// walk payload types here: a child can be the union itself. Only check
// slots we actually construct or read. Value (also $Wire) uses the same
// heap layout, as do the decoder's $Step and reflection's Limit and Constant.
lab_union :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t == nil || t.kind != .Named && t.kind != .Variant do return false
	info := t.info
	if info.kind != .Union || info.is_mutable || info.is_opaque ||
	   len(info.params) != len(t.args) || info.type_decl == nil || info.type_decl.rule != nil || !lab_result_closed(t) {
		return false
	}
	if info.is_prelude {
		switch info.name {
		case "Value", "$Step", "Limit", "Constant", "Recv", "FieldChange", "NestedChange":
		case: return false
		}
	}
	for variant in info.variants {
		if len(variant.fields) != 0 || len(variant.payload) != 0 do return true
	}
	return false // enums use lab_enum
}

// Only the adapter needs to know the physical layout.
Lab_Union :: struct {
	type: ^Type,
	index: int,
	held: int,
}

lab_union_call :: proc(l: ^Lab_Lowering, part: Lab_Union, call: Lab_Call, line: int) -> int {
	l.unions[call.instance] = part
	site := call
	site.symbol = site.instance
	append(&l.fn.calls, site)
	return lab_invoke(l, {op = .Call, kind = site.result, a = len(l.fn.calls) - 1, line = line})
}

lab_union_make :: proc(l: ^Lab_Lowering, e: ^Expr, res: Res_Variant_Call) -> (result: int, success: bool) {
	t := lab_body_type(l, e)
	if l.early || res.info != t.info || len(res.args) != len(t.args) do return 0, false
	return lab_union_construct(l, e, t, res.index, res.slots, nil)
}

// Evaluate in source order, placing each result in declaration order.
// A scalar option occupies two consecutive words even when it is absent.
lab_union_construct :: proc(l: ^Lab_Lowering, e: ^Expr, t: ^Type, index: int, slots: []^Expr, fields: []Record_Field) -> (result: int, success: bool) {
	v := t.info.variants[index]
	if len(fields) != len(v.fields) || len(slots) != len(v.payload) do return 0, false
	n := len(fields) + len(slots)
	if n == 0 || n > LAB_MAX_ENTRY do return 0, false
	positions: [LAB_MAX_ENTRY]int
	items: [LAB_MAX_ENTRY]^Type
	words := 0
	for i in 0..<n {
		raw := len(fields) > 0 ? v.fields[i].type : v.payload[i]
		items[i] = subst(raw, t.info.params, t.args)
		positions[i] = words
		words += lab_option_type(items[i]) ? 2 : 1
	}
	if words > LAB_MAX_ENTRY do return 0, false
	key := lab_record_key(t)
	call := Lab_Call{instance = aprintf("fn_variant_%s_%d", key, index), result = .Obj,
	                 params = make([]Lab_Kind, words), takes = make([]bool, words), args = make([]int, words),
	                 records = make([]string, words + 1)}
	call.records[0] = key
	held := 0
	for i in 0..<n {
		j := i
		slot: ^Expr
		if len(fields) > 0 {
			field := fields[i]
			if field.from_default && len(t.args) != 0 do return 0, false
			slot, j = field.value, -1
			if field.name == "" {
				if i < len(v.fields) do j = i
			} else {
				for f, k in v.fields do if f.name == field.name do j = k
			}
			if j < 0 do return 0, false
		} else do slot = slots[i]
		item, at := items[j], positions[j]
		if slot == nil || call.params[at] != .Void do return 0, false
		actual := lab_body_type(l, slot)
		kind := lab_kind(item)
		if !l.early && (lab_reflected_fields(gf.emitting.f) || lab_generated_reader(gf.emitting.f)) {
			if !lab_decoded_argument(l, &call, at, slot, item) do return 0, false
			if call.params[at] != .Void {
				if call.params[at] == .Obj do held |= 1 << uint(j)
				continue
			}
		}
		if lab_result_inner(item) {
			call.params[at], call.records[at+1] = .Obj, lab_record_key(item)
			if lab_interface(item) {
				call.args[at] = lab_maybe_interface(l, slot, item) or_return
			} else if lab_result_type(item) {
				call.args[at] = lab_result_payload(l, slot, item) or_return
			} else if lab_reply_set(item) && lab_option_type(lab_body_type(l, slot)) {
				call.args[at] = lab_set_expr(l, slot, item) or_return // a pair, made into the set
			} else if lab_reply_set(item) {
				id := lab_set_value(l, slot) or_return
				call.args[at] = lab_set_coerce(l, slot, id, item) or_return
			} else if lab_held_option(item) {
				// `Some(1.0)` may still say its literal's type where the field says float.
				if !types_equal(item, actual) && !(lab_float_option(item) && lab_float_option(actual)) do return 0, false
				call.args[at] = lab_field_value(l, slot) or_return
			} else {
				if !types_equal(item, actual) do return 0, false
				call.args[at] = lab_expr(l, slot) or_return
			}
			append(&l.held_types, item)
			continue
		}
		if item.kind == .Void && actual.kind == .Void {
			call.params[at] = .I64
			call.args[at] = lab_expr(l, slot) or_return
			continue
		}
		if lab_double_type(item) {
			if !lab_double_type(actual) do return 0, false
			call.params[at] = .I64
			call.args[at] = lab_float_value(l, slot) or_return
			continue
		}
		if lab_duration(item) {
			if !types_equal(item, actual) do return 0, false
			call.params[at] = .I64
			call.args[at] = lab_number_value(l, slot, item) or_return
			continue
		}
		if lab_number_type(item) || lab_char_type(item) {
			if !types_equal(item, actual) && !(lab_number_type(item) && lab_number_type(actual)) do return 0, false
			call.params[at] = .I64
			if lab_char_type(item) do call.args[at] = lab_char_value(l, slot) or_return
			else do call.args[at] = lab_number_operand(l, slot, item) or_return
			continue
		}
		if kind == .Obj {
			if !lab_same_object(item, actual) do return 0, false
		} else if lab_char_type(item) || lab_ref_option(item) || kind == .Optional {
			if !types_equal(item, actual) do return 0, false
		} else if kind == .Void || kind != lab_kind(actual) do return 0, false
		_ = lab_taken_argument(l, &call, at, item, slot) or_return
	}
	if held != 0 do call.instance = aprintf("%s_read_%d", call.instance, held)
	return lab_union_call(l, {t, index, held}, call, int(e.pos.line)), true
}

lab_union_index :: proc(t: ^Type, ctor: Pat_Ctor) -> (int, bool) {
	if ctor.info != t.info || len(ctor.parts) == 0 do return 0, false
	for variant, i in t.info.variants {
		if variant.name == ctor.parts[len(ctor.parts) - 1] {
			return i, !ctor.has_args || len(ctor.args) == len(variant.payload)
		}
	}
	return 0, false
}

lab_union_body :: proc(out: ^strings.Builder, part: Lab_Union) {
	variant := part.type.info.variants[part.index]
	name := lab_variant(variant.name)
	key := lab_record_key(part.type)
	sbprintf(out, "sl_%s *r = %s; r->tag = %d; ", key, lab_union_alloc(part.type), part.index)
	at := 0
	for i in 0..<len(variant.fields) + len(variant.payload) {
		named := len(variant.fields) > 0
		member := named ? lab_member(variant.fields[i].name) : tprintf("sl_p%d", i)
		raw := named ? variant.fields[i].type : variant.payload[i]
		item := subst(raw, part.type.info.params, part.type.args)
		if part.held & (1 << uint(i)) != 0 {
			lab_copy_decoded(out, item, tprintf("r->as.%s.%s", name, member), at)
			at += 1
		} else if lab_result_inner(item) {
			lab_result_embed(out, item, tprintf("r->as.%s.%s", name, member), at)
			at += 1
		} else if lab_double_type(item) {
			sbprintf(out, "memcpy(&r->as.%s.%s, &sl_a%d, sizeof(double)); ", name, member, at)
			at += 1
		} else if lab_char_type(item) {
			sbprintf(out, "r->as.%s.%s = (%s)sl_a%d; ", name, member, lab_option_c_type(item), at)
			at += 1
		} else {
			sbprintf(out, "r->as.%s.%s = ", name, member)
			at = lab_value_argument(out, item, at)
			strings.write_string(out, "; ")
		}
	}
	strings.write_string(out, "return r; ")
}
