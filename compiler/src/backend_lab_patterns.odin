package sloppy

import "core:slice"

// MapEntry, like a tuple, is checked as a record pattern.
lab_pattern_record :: proc(t: ^Type) -> bool {
	return t != nil && lab_heap_record(t) &&
	       c_struct_of(t) == nil && len(t.args) == len(t.info.params) && lab_result_closed(t)
}

// Evaluate once. Cache the outer tag across arms, but only inspect a
// nested tag after its enclosing constructor has matched.
lab_pattern_subject :: proc(l: ^Lab_Lowering, e: ^Expr, t: ^Type) -> (id, tag: int, success: bool) {
	if lab_option_type(t) {
		opt := lab_option(l, e) or_return
		return opt.value, opt.present, true
	}
	if lab_number_type(t) {
		id = lab_number_value(l, e, t) or_return
	} else if lab_double_type(t) {
		id = lab_pattern_float(l, e) or_return
	} else if lab_char_type(t) {
		id = lab_char_value(l, e) or_return
	} else {
		// A pattern tests and borrows its subject; the owner stays for every
		// arm and still drops at the end of its scope.
		_, bound := e.res.(Res_Local)
		lent := bound && lab_moves(l, e)
		if lent do lab_lend(l, e)
		value, valid := lab_expr(l, e)
		if lent do lab_lent_end(l, e)
		if !valid do return 0, -1, false
		id = value
	}
	tag = -1
	if lab_union(t) || lab_enum(t) do tag = lab_object_tag(l, t, id, int(e.pos.line))
	if lab_nullable(t) do tag = lab_ref_read(l, t, id, e.pos, true)
	if lab_held_option(t) do tag = lab_result_part(l, e, .Is_Ok, id)
	if lab_reply_set(t) do tag = lab_set_read(l, t, id, e.pos)
	return id, tag, true
}

lab_pattern_tag :: proc(l: ^Lab_Lowering, tag, index, base: int) {
	want := lab_add(l, {op = .Const, kind = .I64, value = i64(index)})
	test := lab_add(l, {op = .Eq, kind = .Bool, a = tag, b = want})
	lab_clause_test(l, base, test, true)
}

// A projected reference may borrow through a temporary parent, or already
// own a reader result. Take just the leaves that survive the pattern.
lab_pattern_bind :: proc(l: ^Lab_Lowering, b: ^Binding, t: ^Type, id: int, tag := -1) -> bool {
	if id < 0 || b == nil || b.is_var || b.boxed || !types_equal(lab_binding_type(l, b), t) do return false
	if lab_float_word(t) do l.floats[b] = id
	else if lab_number_type(t) do l.numbers[b] = id
	else if lab_option_type(t) && tag >= 0 do l.options[b] = {tag, id}
	else do lab_bind_item(l, b, t, lab_option_type(t) ? .Optional : l.fn.code[id].kind, id)
	return true
}

lab_pattern_part :: proc(l: ^Lab_Lowering, owner: int, t: ^Type, i: int, pos: Pos, p: ^Pattern, b: ^Binding, base: int, final: bool) -> bool {
	if p != nil {
		if wild, skip := p.v.(Pat_Wild); skip do return !wild.failed
	}
	variant := t.kind == .Variant
	part := variant ? lab_variant_part(t, i) : t.info.fields[i]
	item := prune(subst(part.type, t.info.params, t.args))
	id: int
	if item.kind == .Void {
		id = lab_add(l, {op = .Const, kind = .I64})
	} else if variant {
		ok: bool
		id, ok = lab_variant_load(l, owner, t, i, item, pos)
		if !ok do return false
	} else if lab_option_type(item) || lab_ref_option(item) || lab_result_inner(item) {
		id = lab_option_projection(l, pos, owner, t, i, item)
	} else if !variant && (lab_double_type(item) || lab_f32_type(item)) && lab_heap_record(t) && c_struct_of(t) == nil {
		key := lab_record_key(t)
		call := Lab_Call{instance = aprintf("fn_float_field_%s_%d", key, i), result = .I64,
		                 params = slice.clone([]Lab_Kind{.Obj}), takes = make([]bool, 1),
		                 records = slice.clone([]string{"", key}), args = slice.clone([]int{owner})}
		id = lab_shape_call(l, {.FloatField, t, i, 0, "", nil}, call, int(pos.line))
	} else if t.info == c.prelude.types["MapEntry"] && (lab_interface(item) || lab_json_box(item) || lab_double_type(item) || lab_f32_type(item)) {
		if lab_interface(item) || lab_json_box(item) do append(&l.held_types, item)
		id = lab_option_projection(l, pos, owner, t, i, item)
	} else {
		kind := lab_kind(item)
		if lab_char_type(item) || lab_nominal_int(item) || lab_narrow_int(item) || l.gen.ir_only != nil && lab_number_type(item) do kind = .I64
		if t.info == c.prelude.types["MapEntry"] {
			if lab_json_opaque(item) do kind = .Obj
			if lab_number_prim(item) do kind = .I64
		}
		if kind == .Void || !lab_field_layout(l, t) do return false
		get := Lab_Field{owner = lab_record_key(t), member = lab_member(part.name), result = kind, mutable = part.is_var}
		if kind == .Obj do get.record = lab_record_key(item)
		id = lab_project(l, owner, get)
	}
	if p == nil do return lab_pattern_bind(l, b, item, id)
	return lab_pattern(l, item, id, p, base, final)
}

lab_pattern_float :: proc(l: ^Lab_Lowering, e: ^Expr) -> (int, bool) {
	if named, ok := e.res.(Res_Const); ok && named.binding.at_start == nil {
		value := named.binding.const_value
		if value != nil && lab_float_type(value.type) && lab_float_digits(value) != "" do return lab_float_value(l, value)
	}
	return lab_float_value(l, e)
}

lab_pattern_test :: proc(l: ^Lab_Lowering, t: ^Type, id, tag: int, p: ^Pattern) -> (test: int, success: bool) {
	if id < 0 do return 0, false
	if lit, literal := p.v.(Pat_Lit); literal {
		if lab_float_type(t) {
			other := lab_pattern_float(l, lit.value) or_return
			return lab_float_call(l, p.pos, "fn_f64_eq", "x0 == x1", .Bool, {id, other}), true
		}
		if lab_enum(t) {
			named, ok := lit.value.res.(Res_Const)
			if !ok || !lab_same_object(t, lab_body_type(l, lit.value)) do return 0, false
			value := lit.value
			if b := named.binding; b.at_start == nil && b.const_value != nil {
				if unit, direct := b.const_value.res.(Res_Unit); direct && unit.info == t.info do value = b.const_value
			}
			other := lab_tag(l, value) or_return
			actual := tag
			if actual < 0 do actual = lab_object_tag(l, t, id, int(p.pos.line))
			return lab_add(l, {op = .Eq, kind = .Bool, a = actual, b = other}), true
		}
		if lab_pattern_record(t) || lab_union(t) || lab_list_item(t) != .Void {
			if _, named := lit.value.res.(Res_Const); !named || !lab_equal_layout(t, lab_body_type(l, lit.value)) do return 0, false
			other := lab_expr(l, lit.value) or_return
			return lab_shape_equal(l, t, id, other, p.pos), true
		}
	}
	return lab_is_test(l, t, id, p)
}

// Each miss owns only the projections made so far. lab_clause_test drops
// those and the earlier bindings, leaving the match subject for the next arm.
// The checker proved the final unguarded arm covers every remaining value.
lab_pattern :: proc(l: ^Lab_Lowering, t: ^Type, id: int, p: ^Pattern, base: int, final: bool, tag := -1) -> bool {
	#partial switch v in p.v {
	case Pat_Wild: return !v.failed
	case Pat_Bind:
		return lab_pattern_bind(l, c.bindings[p], t, id, tag)
	case Pat_Typed:
		// A typed clause or nested pattern has no top-level match walk.
		if l.gen.ir_only != nil && p not_in gf.fc.lab_matches && lab_ir_pattern_miss(p, t) do return false
		if p in gf.fc.lab_matches do return lab_interface_pattern(l, t, p, id, base, final)
		if t.kind == .Set do return lab_set_pattern(l, t, id, tag, p, base, final)
		inst := gf.emitting
		target := subst(c.pattern_types[p], inst.from, inst.to)
		if target == nil || lab_interface(target) do return false
		if target.kind == .Variant {
			if !lab_enum(t) && !lab_union(t) do return false
			owner := Type{kind = .Named, info = t.info, args = t.args}
			if !lab_same_object(&owner, target) do return false
			if !final {
				actual := tag
				if actual < 0 do actual = lab_object_tag(l, t, id, int(p.pos.line))
				lab_pattern_tag(l, actual, target.variant, base)
			}
		} else {
			if !types_equal(t, target) do return false
			// A specialized clause still needs a miss edge to its else.
			if !final do lab_clause_test(l, base, lab_add(l, {op = .Const, kind = .Bool, value = 1}), true)
		}
		return v.name == "_" || lab_pattern_bind(l, c.bindings[p], target, id, tag)
	case Pat_Alt:
		return lab_pattern_alt(l, t, id, v, base, final, tag)
	case Pat_Lit, Pat_Range:
		if is_decimal(t) do return lab_decimal_test(l, id, p, base)
		test, ok := lab_pattern_test(l, t, id, tag, p)
		if !ok do return false
		if !final do lab_clause_test(l, base, test, true)
		return true
	case Pat_Ctor:
		if t.kind == .Set do return lab_set_pattern(l, t, id, tag, p, base, final)
		if v.info == nil || v.info != t.info || len(v.parts) == 0 do return false
		if is_one_value(t) {
			if len(v.args) != 1 do return false
			held := lab_settle_type(t.info.base, t.info.params, t.args)
			return lab_pattern(l, held, id, v.args[0], base, final)
		}
		if t.info == option_info do return lab_option_pattern(l, t, id, tag, v, p.pos, base, final)
		if lab_result_type(t) do return lab_result_pattern(l, t, id, v, p.pos, base, final)
		parent := t
		fields := t.info.fields
		if lab_union(t) || lab_enum(t) {
			index, valid := lab_union_index(t, v)
			if !valid do return false
			if !final {
				actual := tag
				if actual < 0 do actual = lab_object_tag(l, t, id, int(p.pos.line))
				lab_pattern_tag(l, actual, index, base)
			}
			parent = variant_type(t.info, t.args, index)
			fields = t.info.variants[index].fields
			for arg, i in v.args {
				if !lab_pattern_part(l, id, parent, i, arg.pos, arg, nil, base, final) do return false
			}
		} else if !lab_pattern_record(t) || v.has_args do return false
		for &field in v.fields {
			at := -1
			for f, i in fields do if f.name == field.name do at = i
			if at < 0 || !lab_pattern_part(l, id, parent, at, field.pos, field.pattern, c.bindings[&field], base, final) do return false
		}
		return true
	}
	return false
}

// Alternatives share bindings, not projection paths. A miss before the
// last option drops only this attempt. A hit moves its named leaves into
// the same slots as every other hit, before evaluating the guard once.
lab_pattern_alt :: proc(l: ^Lab_Lowering, t: ^Type, id: int, alt: Pat_Alt, base: int, final: bool, tag: int) -> bool {
	if len(alt.options) < 2 do return false
	keys := make([dynamic]rawptr, context.temp_allocator)
	pattern_binding_keys(alt.options[0], &keys)
	Slot :: struct {
		b: ^Binding,
		kind: Lab_Kind,
		value, present: int,
	}
	slots := make([dynamic]Slot, context.temp_allocator)
	for key in keys {
		b := c.bindings[key]
		if b == nil do return false
		if b.name == "_" do continue
		// A nested alternative lists one key per path to the same binding.
		seen := false
		for slot in slots do if slot.b == b do seen = true
		if seen do continue
		item := lab_binding_type(l, b)
		kind := lab_kind(item)
		present := -1
		if kind == .Optional {
			present, kind = lab_join_slot(l, .Bool), .I64
		} else if lab_nullable(item) || lab_aggregate_arg(item) do kind = .Obj
		else if lab_number_type(item) || lab_char_type(item) || lab_double_type(item) do kind = .I64
		if kind == .Void do return false
		append(&slots, Slot{b, kind, lab_join_slot(l, kind), present})
	}
	outer := len(l.owned)
	append(&l.owned, ..l.temps[:])
	clear(&l.temps)
	inner := len(l.owned)
	hits := make([dynamic]int, context.temp_allocator)
	for option, i in alt.options {
		start := len(l.fn.code)
		last := i == len(alt.options)-1
		if !lab_pattern(l, t, id, option, last ? base : inner, final && last, tag) do return false
		end := len(l.fn.code)
		lab_end_expr(l)
		for slot in slots {
			b := slot.b
			value, found := l.locals[b]
			if slot.present >= 0 {
				opt, ok := l.options[b]
				if !ok do return false
				lab_join_store(l, slot.present, opt.present, .Bool)
				value, found = opt.value, true
			} else if !found {
				item := lab_binding_type(l, b)
				if lab_double_type(item) do value, found = l.floats[b]
				else if lab_char_type(item) do value, found = l.chars[b]
				else if lab_number_type(item) do value, found = l.numbers[b]
			}
			if !found do return false
			actual_kind := l.fn.code[value].kind
			if actual_kind == .Obj_Slot || actual_kind == .Str_Slot {
				cell_kind := actual_kind == .Obj_Slot ? Lab_Kind.Obj : Lab_Kind.Str
				if l.fn.code[value].op != .Slot || cell_kind != slot.kind do return false
				value = lab_add(l, {op = .Load, kind = slot.kind, a = value})
				append(&l.owned, value)
				actual_kind = slot.kind
			}
			if actual_kind != slot.kind do return false
			lab_join_store(l, slot.value, value, slot.kind)
		}
		resize(&l.owned, inner)
		if !last {
			append(&hits, lab_add(l, {op = .Jump}))
			lab_patch(l, start, end)
		}
	}
	for at in hits do l.fn.code[at].target = len(l.fn.code)
	append(&l.temps, ..l.owned[outer:])
	resize(&l.owned, outer)
	for slot in slots {
		present := -1
		if slot.present >= 0 do present = lab_join_value(l, slot.present, .Bool)
		value := lab_join_value(l, slot.value, slot.kind)
		if !lab_pattern_bind(l, slot.b, lab_binding_type(l, slot.b), value, present) do return false
	}
	return true
}

lab_pattern_match :: proc(l: ^Lab_Lowering, v: Match_Expr, join: ^Lab_Match_Join, tag_only := -1) -> bool {
	if l.early || len(v.arms) == 0 do return false
	t := lab_body_type(l, v.subject)
	id, tag := -1, tag_only
	if tag_only < 0 {
		ok: bool
		id, tag, ok = lab_pattern_subject(l, v.subject, t)
		if !ok do return false
	}
	owned := len(l.owned)
	defer resize(&l.owned, owned)
	append(&l.owned, ..l.temps[:])
	clear(&l.temps)
	base := len(l.owned)
	// A generic handler may specialize to an infallible callback. Keep Ok
	// even for never: a defaulted Marshal type uses the void decoder,
	// which can succeed with a unit payload.
	arms := v.arms
	if l.gen.ir_only != nil && lab_result_type(t) && t.args[1].kind == .Never {
		reachable := make([dynamic]Match_Arm, context.temp_allocator)
		for arm in arms {
			if ctor, ok := arm.pattern.v.(Pat_Ctor); ok && ctor.info == result_info && len(ctor.parts) > 0 {
				name := ctor.parts[len(ctor.parts)-1]
				if name == "Err" do continue
			}
			append(&reachable, arm)
		}
		arms = reachable[:]
	}
	for arm, i in arms {
		start := len(l.fn.code)
		final := i == len(arms)-1
		if l.gen.ir_only != nil && lab_ir_pattern_miss(arm.pattern, t) do continue
		if gf.fc.lab_misses[arm.pattern] do continue
		if _, typed := arm.pattern.v.(Pat_Typed); typed && !final && arm.guard == nil {
			// Sibling variants can share an instance. Even an exact match
			// on its first specialization still needs a runtime tag test.
			inst := gf.emitting
			if ask, found := gf.fc.lab_matches[arm.pattern]; found {
				final = t.kind != .Set && len(ask.cases) == 0
			} else do final = t.kind != .Variant && types_equal(t, subst(c.pattern_types[arm.pattern], inst.from, inst.to))
		}
		if l.cancel_out != nil && join == nil && final && lab_result_type(t) && lab_forwards_error(arm) {
			lab_result_failure(l, v.subject, id)
			return true
		}
		if !lab_pattern(l, t, id, arm.pattern, base, final, tag) do return false
		lab_end_expr(l)
		if arm.guard != nil && (final || !lab_clause(l, {nil, arm.guard}, base)) do return false
		end := len(l.fn.code)
		if !lab_match_arm(l, join, arm.body, final) do return false
		if final do return true
		resize(&l.owned, base)
		lab_patch(l, start, end)
	}
	return false
}

lab_pattern_let :: proc(l: ^Lab_Lowering, s: ^Stmt, v: Let_Stmt, loop: ^Lab_Loop) -> bool {
	if l.early || v.is_var || let_err_name(v) != "" do return false
	inst := gf.emitting
	t := subst(c.pattern_types[s], inst.from, inst.to)
	if !lab_result_closed(t) || !types_equal(t, lab_body_type(l, v.value)) do return false
	base, start := len(l.owned), len(l.fn.code)
	id, tag, ok := lab_pattern_subject(l, v.value, t)
	if !ok || !lab_pattern(l, t, id, let_pattern(v), base, v.otherwise == nil, tag) do return false
	lab_end_expr(l)
	if v.otherwise == nil do return true
	skip := lab_add(l, {op = .Jump})
	lab_patch(l, start, skip)
	// The failing edge has already dropped any partial bindings.
	bound := slice.clone(l.owned[base:])
	defer delete(bound)
	resize(&l.owned, base)
	falls, valid := lab_sequence(l, v.otherwise, loop, false)
	if !valid || falls do return false
	append(&l.owned, ..bound)
	l.fn.code[skip].target = len(l.fn.code)
	return true
}
