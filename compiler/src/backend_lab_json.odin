package sloppy

import "core:slice"
import "core:strings"

// Only the value slot travels unchanged through the encoder and writer.
// $marshal is the first step of $writeJsonVia (including non-finite checks).
lab_json_param :: proc(inst: ^Instance, i: int) -> bool {
	f := inst.f
	if f.library == "json" && (f.name == "encode" || f.name == "encodeSpelled") do return i == (f.has_self ? 1 : 0)
	if i != 0 do return false
	if f.has_self && f.name == "entries" && f.owner == c.prelude.types["Map"] do return true
	if f.has_self && f.name == "marshal" && len(inst.params) == 1 && is_one_value(inst.params[0]) do return true
	return f.library == "prelude" && (f.name == "$encodeJson" || f.name == "$marshal" || f.name == "$marshalMap" ||
	       f.name == "$number" || f.name == "$marshal_i64" || f.name == "$marshal_u64" || f.name == "$marshal_f32") ||
	       len(inst.params) == 2 && lab_json_out(inst.params[1]) && strings.has_prefix(f.name, "$writeJson")
}

lab_json_option_writer :: proc(f: ^Fn_Info) -> bool {
	return f.library == "prelude" && (f.name == "$writeJsonOption" || f.name == "$writeJsonSpelledOption")
}

// These values may be forwarded to their own concrete writer without
// admitting their representation to general expressions or collections.
lab_json_opaque :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t == nil || !lab_result_closed(t) do return false
	if t.kind == .Prim do return t.prim == .Decimal
	if t.kind == .Set do return len(lab_result_members(t)) > 1
	if t.kind != .Named do return false
	if is_one_value(t) do return !lab_nominal_int(t) && !lab_string_wrapper(t) && !lab_float_word(t) && !lab_f32_type(t) && !lab_char_type(t) && lab_kind(t) == .Void
	return lab_field_option(t) || t.info.is_prelude && t.info.name == "Map" && !lab_table(t)
}

lab_json_box :: proc(t: ^Type) -> bool {
	if !lab_json_opaque(t) do return false
	ct := lab_item_type(t)
	return ct != nil && !ct.heap
}

// A one-value wrapper around a JSON opaque value travels as a held box.
lab_json_wrapper :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t != nil && is_one_value(t) && lab_json_opaque(t) && lab_json_box(t)
}

lab_box_param :: proc(inst: ^Instance, i: int) -> bool {
	t := inst.params[i]
	return lab_aggregate_arg(t) || lab_json_param(inst, i) && lab_json_box(t)
}

// `o.map(f)` of a `u8?`, a `float?` or another option that's held in a box: the box is lent, as one given as an argument is.
lab_option_held_self :: proc(inst: ^Instance) -> bool {
	f := inst.f
	return g.ir_only != nil && f.has_self && f.owner == option_info && f.library == "prelude" && f.decl.body != nil && !lab_option_tag_self(inst) && lab_held_option(inst.params[0])
}

lab_entry_box :: proc(inst: ^Instance, i: int) -> bool {
	if i == 0 && inst.f.has_self {
		// Decimal methods can return self. Give the payload an owner,
		// unlike a borrowed Result match or a tag-only Option entry.
		if lab_decimal_type(inst.params[i]) do return true
		if lab_held_wrapper(inst.params[i]) || lab_option_held_self(inst) do return true
		return lab_json_param(inst, i) && lab_json_box(inst.params[i])
	}
	return lab_box_param(inst, i)
}

// A generated writer reads self.value, never an arbitrary field of an
// opaque type. Only the checked declaration can select the held type.
lab_json_member :: proc(l: ^Lab_Lowering, field: Field_Expr, t, base: ^Type, pos: Pos) -> (result: int, success: bool) {
	if _, local := field.base.res.(Res_Local); !local do return 0, false
	if !reads_held(base, field.name) || !types_equal(t, subst(base.info.base, base.info.params, base.args)) do return 0, false
	id := lab_field_value(l, field.base) or_return
	if lab_kind(t) == .Obj || lab_json_opaque(t) {
		// A wrapper around a pointer or a held box has the same layout.
		return id, lab_record_key(t) == lab_record_key(base)
	}
	return lab_json_payload(l, id, base, t, pos)
}

// A by-value wrapper contains the whole value; an option's payload is
// reached only on the successful edge of lab_option_pass.
lab_json_payload :: proc(l: ^Lab_Lowering, id: int, base, t: ^Type, pos: Pos) -> (result: int, success: bool) {
	kind := lab_kind(t)
	if lab_float_word(t) || lab_number_type(t) || lab_char_type(t) do kind = .I64
	if lab_ref_option(t) || lab_json_opaque(t) do kind = .Obj
	if kind == .Void do return 0, false
	if lab_json_box(t) do append(&l.held_types, t)
	key := lab_record_key(base)
	call := Lab_Call{instance = aprintf("fn_json_held_%s_%d", gf.fc.name, len(l.fn.calls)), result = kind,
	                 params = slice.clone([]Lab_Kind{.Obj}), takes = make([]bool, 1),
	                 records = slice.clone([]string{"", key}), args = slice.clone([]int{id})}
	if kind == .Obj do call.records[0] = lab_record_key(t)
	return lab_shape_call(l, {.JsonHeld, base, 0, 0, "", nil}, call, int(pos.line)), true
}

// A negative ID leaves ordinary arguments (including coercions and
// constructors) to lab_call. Only project values of the exact checked type.
lab_json_value :: proc(l: ^Lab_Lowering, arg: ^Expr, t: ^Type) -> (result: int, success: bool) {
	opaque := lab_json_opaque(t)
	number := lab_number_prim(t) || lab_float_word(t) || lab_char_type(t)
	if opaque && lab_item_type(t) == nil do return 0, false
	if local, ok := arg.res.(Res_Local); ok {
		if slot, found := l.list_slots[local.binding]; found && types_equal(lab_binding_type(l, local.binding), t) {
			kind := lab_kind(t)
			if number || lab_nominal_int(t) do kind = .I64
			if opaque do kind = .Obj
			if kind == .Void do return -1, true
			if lab_json_box(t) do append(&l.held_types, t)
			return lab_list_index(l, slot.key, kind, t, slot.holder, slot.index, arg.pos), true
		}
		if opaque do return lab_field_value(l, arg)
	}
	if field, ok := arg.v.(Field_Expr); ok && !field_optional(field) && !chain_is_optional(field.base) {
		base := lab_body_type(l, field.base)
		if lab_json_opaque(base) && is_one_value(base) do return lab_json_member(l, field, t, base, arg.pos)
		if base != nil && lab_heap_record(base) && c_struct_of(base) == nil {
			if lab_json_box(t) || lab_float_word(t) || lab_f32_type(t) {
				if lab_json_box(t) do append(&l.held_types, t)
				return lab_option_field(l, arg, field)
			}
			if opaque || number do return lab_field(l, arg, field, opaque ? .Obj : .I64)
		}
	}
	if lab_reply_set(t) do return lab_set_value(l, arg)
	if opaque && !lab_aggregate_arg(t) do return 0, false
	return -1, true
}

lab_enum_default :: proc(inst: ^Instance) -> bool {
	f := inst.f
	return f.library == "prelude" && f.owner == nil && f.name == "$madeFromDefaults" &&
	       len(inst.params) == 0 && inst.ret.kind == .Variant && lab_enum(inst.ret)
}

// For a fieldless variant the checker expands the literal to Ok(unit).
// Only fold expect on that proof, with a side-effect-free literal message.
lab_enum_default_value :: proc(l: ^Lab_Lowering, res: Res_Call) -> (int, bool) {
	if !lab_expect(res.f) || res.f.owner != result_info || res.receiver == nil ||
	   len(res.slots) != 1 || res.slots[0] == nil {
		return 0, false
	}
	msg, literal := res.slots[0].v.(String_Lit)
	if !literal || len(msg.parts) != 0 do return 0, false
	made, ok := res.receiver.res.(Res_Variant_Call)
	if !ok || made.info != result_info || made.index != 0 || len(made.slots) != 1 || made.slots[0] == nil do return 0, false
	value := made.slots[0]
	unit, known := value.res.(Res_Unit)
	t := gf.emitting.ret
	if !known || unit.info != t.info || unit.index != t.variant || !types_equal(t, lab_body_type(l, value)) do return 0, false
	return lab_unit(l, value, unit), true
}

// $field carries the entire result of $unmarshal across d.leave(). A
// missing optional field can be Some(None), so a nullable pointer alone
// won't do. Use the same owned aggregate storage as for a held Result,
// without admitting the payload itself as a machine value.
lab_field_option :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t != nil && t.kind == .Named && t.info == option_info && len(t.args) == 1 &&
	       !lab_option_type(t) && !lab_nullable(t) && lab_result_closed(t)
}

lab_field_producer :: proc(f: ^Fn_Info) -> bool {
	if f.library == "json" && f.owner != nil && f.owner.is_prelude && f.owner.name == "Value" do return f.name == "asFloat"
	// Generated readers wrap the raw int, ask the rule, then return
	// Some(wrapper). Keep the concrete option boxed as for numeric primitives.
	if f.owner != nil && f.decl != nil && f.decl.is_generated && (f.name == "$unmarshal" || f.name == "$readJson") {
		t := prune(f.ret)
		return lab_field_option(t) && lab_nominal_int(t.args[0]) && prune(t.args[0]).info == f.owner
	}
	if f.library != "prelude" || f.owner != nil do return false
	switch f.name {
	case "$field", "$tupleItem", "$none", "$jsonAbsent", "$unmarshalOption", "$readJsonOption", "$readJsonSpelledOption",
	     "$decodeJson", "$decodeSpelled", "$readJsonNo": return true
	case "$readJson_i8", "$readJson_i16", "$readJson_i32", "$readJson_i64", "$readJson_u8", "$readJson_u16",
	     "$readJson_u32", "$readJson_u64", "$readJson_float", "$readJson_f32",
	     "$unmarshal_i8", "$unmarshal_i16", "$unmarshal_i32", "$unmarshal_i64", "$unmarshal_u8", "$unmarshal_u16",
	     "$unmarshal_u32", "$unmarshal_u64", "$unmarshal_float", "$unmarshal_f32": return true
	}
	return false
}

lab_field_reader :: proc(inst: ^Instance) -> bool {
	return lab_field_producer(inst.f) && lab_field_option(inst.ret)
}

lab_field_callee :: proc(inst: ^Instance) -> bool {
	f := inst.f
	if f.library != "prelude" do return lab_field_reader(inst) && lab_nominal_int(inst.ret.args[0])
	if f.owner != nil do return f.name == "toFloat" && lab_text_builtin(inst) && lab_float_type(inst.ret.args[0])
	return f.name == "$unmarshal" || f.name == "$readJson" || f.name == "$readJsonSpelled" || lab_field_reader(inst)
}

lab_reflected_fields :: proc(f: ^Fn_Info) -> bool {
	return f != nil && f.library == "prelude" && f.owner == nil && f.specialization != nil &&
	       (f.name == "$unmarshalFields" || f.name == "$readJsonFields")
}

// A decoder can return the exact payload it just read, even if T has
// no standalone IR representation. Keep both outer tags in their own
// layouts: None is a failed read, while Some(None) becomes Ok(None).
lab_json_decoder :: proc(inst: ^Instance) -> bool {
	f := inst.f
	if f.library != "json" do return false
	switch f.name {
	case "$from", "$fromAt", "decode", "decodePlain", "decodeSpelled":
		return inst.ret.info == result_info && lab_result_closed(inst.ret)
	}
	return false
}

lab_tuple_reader :: proc(f: ^Fn_Info) -> bool {
	return f.library == "prelude" && f.owner == nil && (strings.has_prefix(f.name, "$unmarshal$Tuple") ||
	       strings.has_prefix(f.name, "$readJson$Tuple") || strings.has_prefix(f.name, "$readJsonSpelled$Tuple"))
}

lab_generated_reader :: proc(f: ^Fn_Info) -> bool {
	if lab_tuple_reader(f) do return true
	return f.owner != nil && f.decl.is_generated && (f.name == "$readJsonSpelled" || f.name == "$readJsonSpelledInto" ||
	       f.name == "$readJsonInto" || f.name == "$unmarshalInto") && lab_generated_body(f)
}

// Generated readers and local nested options keep boxed Option<F>
// storage. Parameters and the finished record keep their C layout.
lab_field_box :: proc(l: ^Lab_Lowering, t: ^Type) -> bool {
	if l.early do return false
	t := prune(t)
	return lab_held_option(t) || lab_field_option(t)
}

lab_field_value :: proc(l: ^Lab_Lowering, e: ^Expr) -> (result: int, success: bool) {
	if lab_handle_fallback(l, e) do return 0, false
	if local, ok := e.res.(Res_Local); ok {
		// A variable a closure changes, in its box: what's in it now.
		if local.binding != nil && local.binding.boxed && local.binding != l.cancel_out && local.binding != l.held_out {
			if box, made := l.box_locals[local.binding]; made && box.meta.kind == .Obj && types_equal(box.meta.type, lab_body_type(l, e)) {
				return lab_box_get(l, e, local.binding)
			}
		}
		id, found := l.locals[local.binding]
		if !found || !types_equal(lab_binding_type(l, local.binding), lab_body_type(l, e)) do return 0, false
		if local.binding.boxed {
			if local.binding == l.cancel_out do return id, true
			if local.binding != l.held_out do return id, false
		}
		if l.fn.code[id].kind == .Obj_Slot do return lab_local_read(l, id, .Obj), true
		return id, !local.binding.is_var && l.fn.code[id].kind == .Obj
	}
	if t := lab_body_type(l, e); lab_held_option(t) {
		if constant, ok := e.res.(Res_Const); ok {
			if constant.binding.at_start == nil && constant.binding.const_value != nil && constant.binding.const_value != e {
				return lab_field_value(l, constant.binding.const_value)
			}
			return 0, false
		}
		if res, ok := e.res.(Res_Call); ok && lab_lifted(l, e, res) {
			opt := lab_lifted_call(l, e, res) or_return
			return opt.value, true
		}
		// In a chain such as explicit ?? wildcard ?? 0.0, the first
		// choice still carries the full option, including its None tag.
		if v, ok := e.v.(Binary); ok && v.op == .Coalesce && lab_numeric_option(t) &&
		   types_equal(t, lab_body_type(l, v.left)) && types_equal(t, lab_body_type(l, v.right)) {
			box := lab_field_value(l, v.left) or_return
			present := lab_result_part(l, v.left, .Is_Ok, box)
			slot := lab_join_slot(l, .Obj)
			miss := lab_add(l, {op = .Unless, a = present})
			lab_add(l, {op = .Retain, a = box})
			lab_join_store(l, slot, box, .Obj)
			skip := lab_add(l, {op = .Jump})
			l.fn.code[miss].target = len(l.fn.code)
			if !lab_join_arm(l, slot, v.right, .Obj) do return 0, false
			l.fn.code[skip].target = len(l.fn.code)
			return lab_join_value(l, slot, .Obj), true
		}
		if v, ok := e.v.(Index_Expr); ok && !v.optional && (lab_numeric_option(t) || l.gen.ir_only != nil && lab_held_option(t)) do return lab_list_read(l, e, v.base, v.index)
		if field, ok := e.v.(Field_Expr); ok {
			return lab_option_field(l, e, field)
		}
		if attempt, ok := e.v.(Try_Expr); ok do return lab_result_try(l, attempt.value)
		#partial switch _ in e.v {
		case If_Expr, Match_Expr, Block_Expr: return lab_result_expr(l, e)
		}
		if call, ok := e.res.(Res_Value_Call); ok {
			if v, called := e.v.(Call); called {
				if lab_optional_indirect_site(l, e) do return lab_indirect_optional(l, e, v, call)
				return lab_indirect(l, e, v, call)
			}
		}
	} else if branch, ok := e.v.(If_Expr); ok do return lab_if_value(l, e, branch, .Obj)
	// Decode failure is a real outer None. A JSON null instead reaches
	// the Some constructor below with an absent inner option.
	if none, ok := e.res.(Res_Unit); ok {
		if none.info != option_info || none.index != 1 do return 0, false
		return lab_result_part(l, e, .None, -1), true
	}
	// A default on an optional field supplies Some(default), even when
	// that default itself is None.
	if some, ok := e.res.(Res_Variant_Call); ok {
		if some.info != option_info || some.index != 0 || len(some.slots) != 1 || some.slots[0] == nil do return 0, false
		item := prune(lab_body_type(l, e).args[0])
		arg := some.slots[0]
		if lab_result_type(item) {
			id := lab_result_payload(l, arg, item) or_return
			return lab_result_part(l, e, .Ok, id), true
		}
		if lab_reply_set(item) {
			id := lab_set_expr(l, arg, item) or_return
			return lab_result_part(l, e, .Ok, id), true
		}
		if !types_equal(item, lab_body_type(l, arg)) do return 0, false
		// `let inner = read() else ...; Some(inner)` is the original
		// successful box. Only the outer Some needs a new tag.
		if box, found := lab_decoded_local(l, arg, item); found do return box, true
		if lab_decimal_type(item) {
			id := lab_expr(l, arg) or_return
			return lab_result_part(l, e, .Ok, id), true
		}
		if lab_field_option(item) {
			inner := lab_field_value(l, arg) or_return
			return lab_result_part(l, e, .Some_Box, inner), true
		}
		if lab_option_type(item) {
			opt := lab_option(l, arg) or_return
			return lab_result_part(l, e, .Ok, opt.value, present = opt.present), true
		}
		if !lab_ref_option(item) {
			word := lab_field_word(l, arg, item) or_return
			return lab_result_part(l, e, .Some_Word, word), true
		}
		id := lab_ref_value(l, arg) or_return
		return lab_result_part(l, e, .Ok, id), true
	}
	op := lab_call(l, e, false) or_return
	return lab_invoke(l, op), true
}

// Numeric readers return Some(n) or Some(T(n)). Keep the original checked
// conversions; only the Some adapter interprets a word as its payload.
lab_field_word :: proc(l: ^Lab_Lowering, e: ^Expr, t: ^Type) -> (result: int, success: bool) {
	if lab_float_word(t) do return lab_float_value(l, e)
	if lab_number_type(t) && (lab_field_reader(gf.emitting) || t.kind == .Prim || lab_nominal_int(t) || lab_f32_type(t)) do return lab_number_value(l, e, t)
	// A reflected f.default can be a scalar literal even when Option<F>
	// normally travels boxed. Keep the rule selected during discovery.
	if !lab_reflected_fields(gf.emitting.f) do return 0, false
	v, call := e.v.(Call)
	res, conv := e.res.(Res_Conversion)
	if !call || !conv || v.asks || v.unchecked || call_made(v) != nil || len(v.args) != 1 ||
	   !is_one_value(t) || res.info != t.info || len(t.args) != 0 || !types_equal(t.info.base, t_int) {
		return 0, false
	}
	arg := v.args[0].value
	if _, literal := arg.v.(Int_Lit); !literal || !types_equal(lab_body_type(l, arg), t_int) do return 0, false
	id := lab_expr(l, arg) or_return
	if e.rule_proved || rule_of(t.info) == nil do return id, true
	if gf.fc.lab_rules[e].why == "" do return 0, false
	return lab_check_rule(l, e, t, id)
}

// The outer tag tests decode success. Only then extract a second
// (possibly absent) option, retaining a reference before dropping its box.
// For a payload with no standalone IR representation, bind the proven
// box separately. Only Some, Ok and field construction may use it.
lab_field_bind :: proc(l: ^Lab_Lowering, e: ^Expr, b: ^Binding, otherwise: ^Block = nil, loop: ^Lab_Loop = nil) -> bool {
	t := lab_body_type(l, e).args[0]
	box, ok := lab_field_value(l, e)
	if !ok do return false
	present := lab_result_part(l, e, .Is_Ok, box)
	if !lab_option_pass(l, present, otherwise, loop) do return false
	if lab_json_option_writer(gf.emitting.f) {
		id, valid := lab_json_payload(l, box, lab_body_type(l, e), t, e.pos)
		if !valid || !lab_pattern_bind(l, b, t, id) do return false
	} else if lab_ref_option(t) || lab_option_type(t) || lab_result_type(t) || lab_reply_set(t) || lab_numeric_option(lab_body_type(l, e)) ||
	          lab_numeric_option(t) {
		// `if let v = x` of an `Option<float?>`, whose `float?` is held in a box of its own.
		if !lab_result_bind(l, e, box, b, true) do return false
	} else {
		// `var id = find(...) else { ... }` of a wrapped int keeps it in a slot of its own, as a `var` of one is.
		var_int := b != nil && b.is_var && otherwise != nil && lab_nominal_int(t) && !lab_json_decoder(gf.emitting)
		if b == nil || b.boxed || b.is_var && !var_int || !types_equal(lab_binding_type(l, b), t) {
			return false
		}
		// A scalar wrapper is copied out of the box, whether a miss jumps
		// to the if's else or runs a let's else block, which exits.
		if lab_nominal_int(t) && (otherwise == nil || !lab_json_decoder(gf.emitting)) {
			l.numbers[b] = lab_result_part(l, e, .Value, box)
			if var_int && l.defer_vars[b] {
				value := l.numbers[b]
				delete_key(&l.numbers, b)
				return lab_defer_cell(l, b, e, value)
			}
			if var_int do l.numbers[b] = lab_add(l, {op = .Slot, kind = .Slot, a = l.numbers[b]})
		} else {
			if otherwise == nil && !lab_json_decoder(gf.emitting) do return false
			lab_take(l, box)
			append(&l.owned, box)
			l.decoded[b] = box
		}
	}
	lab_end_expr(l)
	return true
}

lab_decoded_local :: proc(l: ^Lab_Lowering, e: ^Expr, ft: ^Type) -> (int, bool) {
	local, ok := e.res.(Res_Local)
	if !ok do return 0, false
	id, bound := l.decoded[local.binding]
	return id, bound && types_equal(lab_binding_type(l, local.binding), ft) && types_equal(lab_body_type(l, e), ft)
}

// A record and a named or positional variant use the same checked
// initializers. Fill a slot only for the special decoded representations;
// ordinary fields go through the constructor's normal argument checks.
lab_decoded_argument :: proc(l: ^Lab_Lowering, call: ^Lab_Call, at: int, e: ^Expr, t: ^Type) -> bool {
	source, miss := lab_decoded_source(l, e, t)
	if lab_char_type(t) {
		call.params[at] = .I64
		if source == nil {
			id, ok := lab_char_value(l, e)
			call.args[at] = id
			return ok
		}
		opt, ok := lab_option(l, source)
		if !ok || !lab_option_pass(l, opt.present, miss, nil) do return false
		call.args[at] = opt.value
		return true
	}
	box, bound := lab_decoded_local(l, e, t)
	if source != nil {
		box, bound = lab_field_value(l, source)
		if !bound || !lab_option_pass(l, lab_result_part(l, source, .Is_Ok, box), miss, nil) do return false
	}
	if bound do call.params[at], call.args[at], call.records[at+1] = .Obj, box, lab_record_key(option_of(t))
	return true
}

// Both reflected readers finish a field with
// `if let value = parts[i] { value } else { return None }`. A wrapper or
// by-value union need not have a lab_kind: keep the Option<F> intact and
// lend the successful box to the record constructor. The failure block
// still runs in IR, cleaning up any earlier initializers.
lab_decoded_source :: proc(l: ^Lab_Lowering, e: ^Expr, ft: ^Type) -> (^Expr, ^Block) {
	if !lab_reflected_fields(gf.emitting.f) || lab_option_type(ft) || lab_nullable(ft) || !types_equal(ft, lab_body_type(l, e)) {
		return nil, nil
	}
	v, ok := e.v.(If_Expr)
	if !ok || v.let_name == "" || len(if_clauses(v)) != 0 || v.cond == nil || v.otherwise == nil || len(v.then.stmts) != 1 {
		return nil, nil
	}
	t := lab_body_type(l, v.cond)
	if !(lab_field_option(t) || lab_char_option(t)) || !types_equal(t.args[0], ft) do return nil, nil
	then, expr := v.then.stmts[0].v.(Expr_Stmt)
	otherwise, block := v.otherwise.v.(Block_Expr)
	if !expr || !block do return nil, nil
	local, read := then.expr.res.(Res_Local)
	if !read || local.binding == nil || local.binding != c.bindings[e] || !types_equal(lab_binding_type(l, local.binding), ft) {
		return nil, nil
	}
	return v.cond, otherwise.block
}

// The decoder and each saved problem are ordinary generated records. Their
// lists keep separate concrete keys, as do the steps inside those lists.
lab_decoding_record :: proc(t: ^Type) -> bool {
	return t.kind == .Named && t.info.is_prelude && t.info.kind == .Record &&
	       len(t.args) == 0 && (t.info.name == "$Decoding" || t.info.name == "$Problem")
}

// Root and T don't occur in the steps, but both belong to the path's
// concrete layout key. Located, the interface, has a different ABI.
lab_field_path :: proc(t: ^Type) -> bool {
	_, _, path := place_of(t)
	return path && lab_result_closed(t)
}

// Reuse the immortal path from this instance's ordinary walk. An index
// or key computed at runtime instead constructs the steps in source order.
lab_path_literal :: proc(l: ^Lab_Lowering, e: ^Expr, t: ^Type, v: Record_Lit) -> (int, bool) {
	if l.early || !v.constant || v.asks || !lab_field_path(t) do return 0, false
	if l.gen.ir_only != nil {
		if !resolved_data(e) do return lab_make_record(l, e, t, v.fields, nil, false)
		return lab_ir_static(l, e, e, t)
	}
	data, found := gf.fc.lab_paths[e]
	if !found || !types_equal(t, data.type) do return 0, false
	if data.name == "" do return lab_make_record(l, e, t, v.fields, nil, false)
	call := Lab_Call{instance = aprintf("fn_static_%s_%d", gf.fc.name, len(l.fn.calls)),
	                 result = .Obj, records = slice.clone([]string{lab_record_key(t)})}
	l.globals[call.instance] = data.name
	return lab_text_call(l, e, call), true
}

lab_located :: proc(t: ^Type) -> bool {
	return t.kind == .Named && t.info.is_prelude && t.info.kind == .Interface &&
	       t.info.name == "Located" && len(t.args) == 2 && lab_result_closed(t)
}

lab_located_path :: proc(l: ^Lab_Lowering, e: ^Expr, res: Res_Call) -> (int, bool) {
	if res.receiver == nil || len(res.slots) != 0 do return 0, false
	iface := lab_body_type(l, res.receiver)
	if !lab_located(iface) do return 0, false
	t := lab_body_type(l, e)
	if res.f.owner != iface.info || !res.f.has_self || len(iface.info.methods) != 1 || !lab_field_path(t) ||
	   !types_equal(t.args[0], iface.args[0]) || !types_equal(t.args[1], iface.args[1]) {
		return 0, false
	}
	id, found := lab_interface_value(l, res.receiver)
	if !found do return 0, false
	lab_need_interface(l, iface)
	key := lab_record_key(iface)
	call := Lab_Call{instance = aprintf("fn_located_%s", key), result = .Obj,
	                 params = slice.clone([]Lab_Kind{.Obj}), takes = make([]bool, 1),
	                 args = slice.clone([]int{id}), records = slice.clone([]string{lab_record_key(t), key})}
	return lab_shape_call(l, {.Path, iface, 0, 0, "", nil}, call, int(e.pos.line)), true
}

// Both use SlHandle, but their payloads and drops differ. Only the counted
// handle crosses the IR boundary, under the key of its own concrete type.
lab_json_in :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t != nil && t.kind == .Named && t.info.is_prelude && t.info.kind == .Foreign &&
	       t.info.name == "$JsonIn" && len(t.args) == 0 && t.info.drops != nil && t.info.drops.name == "sl_json_in_free"
}

lab_json_out :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t != nil && t.kind == .Named && t.info.is_prelude && t.info.kind == .Foreign &&
	       t.info.name == "$JsonOut" && len(t.args) == 0 && t.info.drops != nil && t.info.drops.name == "sl_json_free"
}

// These return actual signed integers (including negative error indicators).
lab_json_int_op :: proc(name: string) -> bool {
	switch name {
	case "sl_json_in_key", "sl_json_in_item", "sl_json_in_mark", "sl_json_in_int", "sl_json_in_left", "sl_json_in_peek": return true
	}
	return false
}

// The reader borrows text->bytes and the spelling tag until its last use.
// These decoders keep the reader local. A lent parameter lives through the
// call; an owned one precedes the reader in the reverse-order cleanup list.
lab_json_input :: proc(l: ^Lab_Lowering, arg: ^Expr, index: int) -> bool {
	f := gf.emitting.f
	if arg == nil || index >= len(f.bindings) || !lab_json_reads_param(f, index) do return false
	local, ok := arg.res.(Res_Local)
	if !ok || local.binding == nil || local.binding != f.bindings[index] || local.binding.boxed || local.binding.is_var do return false
	id, found := l.locals[local.binding]
	return found && l.fn.code[id].op == .Arg && types_equal(lab_binding_type(l, local.binding), t_string)
}

// Whether this parameter of this function is what a JSON reader reads, and so stays its parameter, never moved: see `lab_json_input`.
lab_json_reads_param :: proc(f: ^Fn_Info, index: int) -> bool {
	if f.owner != nil do return false
	if f.library == "prelude" do return f.name == "$decodeSpelled" || index == 0 && f.name == "$decodeJson"
	return index == 0 && f.library == "json" && f.name == "decodeList"
}

// gen_extern_call has already reached these checked runtime declarations.
// They borrow every input (including strings with embedded NULs). The
// drops are still the handles' own.
lab_json_call :: proc(l: ^Lab_Lowering, e: ^Expr, res: Res_Call) -> (result: int, success: bool) {
	f := res.f
	n := len(res.slots)
	if l.early || f.library != "prelude" || f.owner != nil || !f.decl.is_extern || f.decl.is_blocking ||
	   f.decl.c_name != "" || f.decl.c_sig == nil || !f.decl.c_sig.checked ||
	   n != len(f.params) || !types_equal(f.ret, lab_body_type(l, e)) {
		return 0, false
	}
	if l.gen.ir_only != nil {
		if !lab_ir_bundle_signature(l.gen, f) || !lab_ir_require(l.gen, f.ret) do return 0, false
		for p in f.params do if !lab_ir_require(l.gen, p.type) do return 0, false
	}
	if f.name == "sl_json_new" {
		if n != 0 || !lab_json_out(f.ret) do return 0, false
		line := int(e.pos.line)
		call := Lab_Call{instance = aprintf("fn_json_new_%s_%d", gf.fc.name, len(l.fn.calls)),
		                 result = .Obj, records = slice.clone([]string{lab_record_key(f.ret)})}
		return lab_shape_call(l, {.JsonNew, f.ret, line, 0, "", nil}, call, line), true
	}
	if f.name == "sl_json_in_new" {
		if n != 2 || !lab_json_in(f.ret) || !lab_json_input(l, res.slots[0], 0) ||
		   res.slots[1] == nil || !types_equal(lab_body_type(l, res.slots[1]), t_int) {
			return 0, false
		}
		text := lab_expr(l, res.slots[0]) or_return
		depth := lab_expr(l, res.slots[1]) or_return
		line := int(e.pos.line)
		call := Lab_Call{instance = aprintf("fn_json_in_new_%s_%d", gf.fc.name, len(l.fn.calls)),
		                 result = .Obj, records = slice.clone([]string{lab_record_key(f.ret), "", ""}),
		                 params = slice.clone([]Lab_Kind{.Str, .I64}), args = slice.clone([]int{text, depth}), takes = make([]bool, 2)}
		return lab_shape_call(l, {.JsonNew, f.ret, line, 0, "", nil}, call, line), true
	}
	if n < 1 || n > 4 do return 0, false
	if types_equal(f.params[0].type, t_string) do return lab_bytes_codec(l, e, res)
	kind := lab_kind(f.ret)
	if lab_json_in(f.params[0].type) {
		switch f.name {
		case "sl_json_in_finished", "sl_json_in_failed", "sl_json_in_object", "sl_json_in_array", "sl_json_in_key_is",
		     "sl_json_in_key_spelled", "sl_json_in_tag_is", "sl_json_in_note", "sl_json_in_skip", "sl_json_in_null",
		     "sl_json_in_bool", "sl_json_in_hidden":
			if kind != .Bool do return 0, false
		case "sl_json_in_leave", "sl_json_in_resume_list", "sl_json_in_spell":
			if f.ret.kind != .Void do return 0, false
			if f.name == "sl_json_in_spell" && (n != 3 || !lab_json_input(l, res.slots[2], 2)) do return 0, false
			kind = .I64
		case "sl_json_in_text", "sl_json_in_number_or_text", "sl_json_in_tag_free":
			// These return an owned SlString or NULL, exactly the reference
			// option ABI. The verifier sees the option key, not the payload.
			if !lab_ref_option(f.ret) || lab_kind(f.ret.args[0]) != .Str do return 0, false
			kind = .Obj
		case "sl_json_in_last_key":
			if n != 1 || !types_equal(f.ret, t_string) do return 0, false
		case "sl_json_in_float":
			if n != 1 || !lab_float_type(f.ret) do return 0, false
			kind = .I64
		case "sl_json_in_u64":
			if n != 1 || !lab_u64_type(f.ret) do return 0, false
			kind = .I64
		case:
			if !lab_json_int_op(f.name) || kind != .I64 do return 0, false
		}
	} else {
		if !lab_json_out(f.params[0].type) do return 0, false
		switch f.name {
		case "sl_json_raw", "sl_json_text", "sl_json_int", "sl_json_spell", "sl_json_spells",
		     "sl_json_numbers", "sl_json_sparse", "sl_json_none", "sl_json_decimal", "sl_json_key", "sl_json_take", "sl_json_base64":
			if f.ret.kind == .Void do kind = .I64
			else if kind != .Str && kind != .Bool do return 0, false
		case "sl_json_tag":
			if n != 4 || !lab_ref_option(f.ret) || !types_equal(f.ret.args[0], t_string) do return 0, false
			kind = .Obj
		case: return 0, false
		}
	}
	call := Lab_Call{instance = aprintf("fn_%s", f.name), result = kind, params = make([]Lab_Kind, n),
	                 args = make([]int, n), takes = make([]bool, n), records = make([]string, n + 1)}
	if kind == .Obj do call.records[0] = lab_record_key(f.ret)
	call.records[1] = lab_record_key(f.params[0].type)
	for arg, i in res.slots {
		t := f.params[i].type
		if arg == nil || !types_equal(t, lab_body_type(l, arg)) || i > 0 && !lab_simple_type(t) do return 0, false
		call.params[i] = lab_kind(t)
		call.args[i] = lab_expr(l, arg) or_return
	}
	return lab_text_call(l, e, call), true
}

lab_json_bridge :: proc(out: ^strings.Builder, call: Lab_Call) -> bool {
	if !strings.has_prefix(call.instance, "fn_sl_json_") do return false
	name := strings.trim_prefix(call.instance, "fn_")
	if name == "sl_json_in_float" || name == "sl_json_in_u64" {
		// All 64 bits travel intact, including negative zero and the top
		// half of the unsigned range. Neither is a signed IR operand.
		sbprintf(out, "%s v = %s(((SlHandle *)sl_a0)->handle); int64_t bits; memcpy(&bits, &v, sizeof bits); return bits; }}\n",
		         name == "sl_json_in_float" ? "double" : "uint64_t", name)
		return true
	}
	unit := call.result == .I64 && !lab_json_int_op(name)
	if !unit do strings.write_string(out, "return ")
	sbprintf(out, "%s(((SlHandle *)sl_a0)->handle", name)
	for i in 1..<len(call.params) do sbprintf(out, ", sl_a%d", i)
	strings.write_string(out, "); ")
	if unit do strings.write_string(out, "return 0; ")
	strings.write_string(out, "}\n")
	return true
}
