package sloppy

import "core:slice"

// find_instance can share a method like Box<T>.held across a union and
// its variants. Only after discovery has chosen that exact method, accept
// the shared pointer ABI for its receiver and result.
lab_bound_result :: proc(a, b: ^Type) -> bool {
	if types_equal(a, b) do return true
	if !lab_union(a) || !lab_union(b) || a.info != b.info do return false
	for arg, i in a.args do if !types_equal(arg, b.args[i]) do return false
	return true
}

lab_bound_receiver :: proc(a, b: ^Type) -> bool {
	if !lab_heap_record(a) || !lab_heap_record(b) || a.info != b.info || len(a.args) != len(b.args) do return false
	for arg, i in a.args do if !lab_bound_result(arg, b.args[i]) do return false
	return true
}

// Result.ok can share its ordinary instance across sibling variants. For
// the checker's infallible variant literals, lower Ok(made).ok() as Some(made)
// without using a sibling's result type or skipping the payload expression.
lab_variant_ok :: proc(l: ^Lab_Lowering, res: Res_Call, item: ^Type) -> ^Expr {
	if item.kind != .Variant || !lab_union(item) || res.f.owner != result_info || res.f.name != "ok" ||
	   res.f.library != "prelude" || !res.f.has_self || res.receiver == nil || len(res.slots) != 0 {
		return nil
	}
	t := lab_body_type(l, res.receiver)
	if !lab_result_type(t) || !types_equal(t.args[0], item) do return nil
	if lit, ok := res.receiver.v.(Record_Lit); ok && lit.asks && !lit.constant && record_from(lit) == nil && !lit.rest {
		if r, known := res.receiver.res.(Res_Record); known && r.info == item.info && r.variant == item.variant {
			return res.receiver
		}
	}
	made, ok := res.receiver.res.(Res_Variant_Call)
	if !ok || made.info != result_info || made.index != 0 || len(made.slots) != 1 || made.slots[0] == nil do return nil
	if !types_equal(lab_body_type(l, made.slots[0]), item) do return nil
	return made.slots[0]
}

// Specialization may depend on the *variant*, even though its ABI uses
// the enclosing union's pointer, or an enum's word, as xml_shape's
// `fieldsInto<v.Type>` of a case of one. Never pick a sibling by its layout key.
lab_variant_param :: proc(inst: ^Instance, i: int) -> bool {
	f := inst.f
	t := inst.params[i]
	at := f.has_self ? i - 1 : i
	return t.kind == .Variant && (lab_union(t) || lab_enum(t)) && at >= 0 &&
	       types_equal(t, subst(f.params[at].type, inst.from, inst.to))
}

// Use declaration indices on both sides of the ABI. The checker's
// fields_of can omit library-private fields depending on the caller.
lab_variant_part :: proc(base: ^Type, i: int) -> Field {
	v := base.info.variants[base.variant]
	if i < len(v.fields) do return v.fields[i]
	at := i - len(v.fields)
	return Field{name = tprintf("%d", at), type = v.payload[at]}
}

// fieldsOf<V>() rewrites f.get(x) into a checked field read, with a
// numeric name for a positional payload. Include the active variant in
// the projection key, even for siblings with identical payload types.
lab_variant_field :: proc(l: ^Lab_Lowering, e: ^Expr, field: Field_Expr, base: ^Type) -> (result: int, success: bool) {
	if l.early || field_optional(field) || base == nil || !lab_union(base) do return 0, false
	t := lab_body_type(l, e)
	if base.kind == .Named {
		// A named union's shared field: the checker proved every variant has it,
		// and field_place selects the active variant's member.
		part, found := find_field(base, field.name)
		if !found || !types_equal(t, part.type) do return 0, false
		kind := lab_kind(t, l.private_owner)
		if lab_number_type(t) do kind = .I64
		if kind == .Void || kind == .Optional || lab_interface(t) || lab_result_type(t) ||
		   lab_ref_option(t) || lab_float_type(t) || lab_f32_type(t) || lab_held_option(t) || lab_held_wrapper(t) {
			return 0, false
		}
		owner := lab_expr(l, field.base) or_return
		key := lab_record_key(base)
		call := Lab_Call{instance = aprintf("fn_union_field_%s_%s_%d", key, lab_member(field.name), len(l.fn.calls)),
		                 result = kind, params = slice.clone([]Lab_Kind{.Obj}), takes = make([]bool, 1),
		                 records = slice.clone([]string{"", key}), args = slice.clone([]int{owner})}
		if kind == .Obj do call.records[0] = lab_record_key(t)
		return lab_shape_call(l, {.UnionField, base, 0, 0, field.name, t}, call, int(e.pos.line)), true
	}
	if base.kind != .Variant do return 0, false
	v := base.info.variants[base.variant]
	for i in 0 ..< len(v.fields) + len(v.payload) {
		part := lab_variant_part(base, i)
		if part.name != field.name do continue
		if part.is_var || !types_equal(t, subst(part.type, base.info.params, base.args)) do return 0, false
		owner := lab_expr(l, field.base) or_return
		return lab_variant_load(l, owner, base, i, t, e.pos)
	}
	return 0, false
}

lab_variant_load :: proc(l: ^Lab_Lowering, owner: int, base: ^Type, i: int, t: ^Type, pos: Pos) -> (int, bool) {
	kind := lab_kind(t)
	if lab_result_inner(t) {
		append(&l.held_types, t)
		kind = .Obj
	}
	if lab_ref_option(t) do kind = .Obj
	if lab_char_type(t) || lab_double_type(t) || lab_number_type(t) do kind = .I64
	if kind == .Void || !ir_only_build && c_struct_of(t) != nil do return 0, false
	key := lab_record_key(base)
	call := Lab_Call{instance = aprintf("fn_variant_field_%s_%d_%d", key, base.variant, i),
	                 result = kind, params = slice.clone([]Lab_Kind{.Obj}), takes = make([]bool, 1),
	                 args = slice.clone([]int{owner}), records = slice.clone([]string{"", key})}
	if kind == .Obj do call.records[0] = lab_record_key(t)
	return lab_shape_call(l, {.VariantField, base, i, 0, "", nil}, call, int(pos.line)), true
}
