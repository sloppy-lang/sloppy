package sloppy

// Keep a producer's ordinary by-value result intact until cleanup. Only
// the outer tag may be read; this does not admit either payload to lab_kind.
lab_held_union :: proc(t: ^Type) -> bool {
	t := prune(t)
	return lab_field_option(t) || t != nil && t.kind == .Named && t.info == result_info && len(t.args) == 2 && lab_result_closed(t)
}

lab_tag_box :: proc(t: ^Type) -> bool {
	return lab_held_union(t) && !lab_result_abi(t)
}

lab_tag_call :: proc(l: ^Lab_Lowering, e: ^Expr) -> (result: int, success: bool) {
	inst := gf.fc.lab_calls[e]
	if inst == nil || !lab_tag_box(inst.ret) || !types_equal(inst.ret, lab_body_type(l, e)) do return 0, false
	op := lab_call(l, e, false, tag_box = true) or_return
	// A checked builtin with a site-specific adapter needs that adapter's
	// own result ABI. Never replace it with a plain aggregate import.
	if l.fn.calls[op.a].instance != inst.name do return 0, false
	return lab_invoke(l, op), true
}

lab_result_projection :: proc(e: ^Expr) -> bool {
	res, ok := e.res.(Res_Call)
	return ok && res.f.library == "prelude" && res.f.owner == result_info && res.receiver != nil &&
	       (res.f.name == "ok" || res.f.name == "err") && len(res.slots) == 0 && param_borrowed(res.f, 0)
}

// Some and Ok have tag zero. In r.err().isNone() the outer None means
// Ok, regardless of whether the error payload can itself be absent.
lab_tag_test :: proc(l: ^Lab_Lowering, e: ^Expr, first: bool) -> (result: int, success: bool) {
	t := lab_body_type(l, e)
	if t == nil || t.kind != .Named || t.info != result_info && t.info != option_info do return 0, false
	if t.info == option_info && lab_result_projection(e) {
		res := e.res.(Res_Call)
		if lab_body_type(l, res.receiver).info != result_info do return 0, false
		return lab_tag_test(l, res.receiver, first == (res.f.name == "ok"))
	}
	if lab_option_type(t) {
		opt := lab_option(l, e) or_return
		return first ? opt.present : lab_not(l, opt.present), true
	}
	if field, ok := e.v.(Field_Expr); ok && !field_optional(field) && !chain_is_optional(field.base) {
		tag := lab_option_field(l, e, field, tag_only = true) or_return
		want := lab_add(l, {op = .Const, kind = .I64, value = first ? 0 : 1})
		return lab_add(l, {op = .Eq, kind = .Bool, a = tag, b = want}), true
	}
	if lab_nullable(t) {
		base := len(l.temps)
		id := lab_ref_borrow_value(l, e) or_return
		present := lab_ref_present(l, e, id)
		// As below: a fresh receiver goes before the next operand, which a
		// handle's `drops` can show.
		if n := len(l.temps); n > base && l.temps[n-1] == id && l.assert_values == nil {
			pop(&l.temps)
			lab_add(l, {op = .Release, a = id})
		}
		return first ? present : lab_not(l, present), true
	}
	box: int
	base := len(l.temps)
	_, local := e.res.(Res_Local)
	if lab_result_type(t) {
		box = lab_result_expr(l, e) or_return
	} else if lab_field_box(t) || local && lab_tag_box(t) {
		box = lab_field_value(l, e) or_return
	} else if lab_tag_box(t) {
		box = lab_tag_call(l, e) or_return
	} else do return 0, false
	test := lab_result_part(l, e, first ? .Is_Ok : .Is_Err, box)
	// Drop a fresh receiver before the next
	// operand. Both guards have already recorded its cleanup.
	if n := len(l.temps); n > base && l.temps[n-1] == box && l.assert_values == nil {
		pop(&l.temps)
		lab_add(l, {op = .Release, a = box})
	}

	return test, true
}

// A tag alone proves `is .Null` or `is .Text(_)`, but not `is .Text("x")`.
lab_is_tag_only :: proc(ctor: Pat_Ctor) -> bool {
	if ctor.has_fields do return false
	for arg in ctor.args {
		if wild, skip := arg.v.(Pat_Wild); !skip || wild.failed do return false
	}
	return true
}

// The subject has already been evaluated, including for alternatives.
// Reuse match's literal, range and enum tests with a boolean join.
lab_is_test :: proc(l: ^Lab_Lowering, t: ^Type, id: int, p: ^Pattern) -> (result: int, success: bool) {
	info: ^Named_Info
	if lab_enum(t) || lab_union(t) {
		if ctor, ok := p.v.(Pat_Ctor); ok {
			if !lab_is_tag_only(ctor) do return 0, false
			index := lab_union_index(t, ctor) or_return
			want := lab_add(l, {op = .Const, kind = .I64, value = i64(index)})
			return lab_add(l, {op = .Eq, kind = .Bool, a = id, b = want}), true
		}
		info = t.info
	} else if lab_kind(t) == .Bool {
		lit, ok := p.v.(Pat_Lit)
		if !ok do return 0, false
		b, valid := lit.value.v.(Bool_Lit)
		if !valid do return 0, false
		return b.value ? id : lab_not(l, id), true
	} else if lab_kind(t) != .I64 && !lab_narrow_int(t) && !types_equal(t, t_string) && !lab_char_type(t) do return 0, false
	slot := lab_join_slot(l, .Bool)
	start := len(l.fn.code)
	if !lab_match_test(l, id, p, false, info, false) do return 0, false
	one := lab_add(l, {op = .Const, kind = .I64, value = 1})
	lab_add(l, {op = .Store, a = slot, b = one})
	lab_patch(l, start, one)
	return lab_join_value(l, slot, .Bool), true
}

lab_is :: proc(l: ^Lab_Lowering, v: Is_Expr) -> (result: int, success: bool) {
	e := v.value
	t := prune(lab_body_type(l, e))
	if t.kind == .Set {
		if !lab_reply_set(t) do return 0, false
		base := len(l.temps)
		box := lab_set_value(l, e) or_return
		tag := lab_set_read(l, t, box, e.pos)
		if n := len(l.temps); n > base && l.temps[n-1] == box {
			pop(&l.temps)
			lab_add(l, {op = .Release, a = box})
		}
		at := lab_pattern_member(l, t, v.pattern)
		want := lab_add(l, {op = .Const, kind = .I64, value = i64(at)})
		if at < 0 do want = lab_add(l, {op = .Const, kind = .I64, value = -1})
		return lab_add(l, {op = .Eq, kind = .Bool, a = tag, b = want}), true
	}
	if t.kind != .Named || t.info != option_info && t.info != result_info {
		// A record asked whether it's itself, as `e is Missing` where `e` is a `Missing`, with nothing in the pattern to test: said
		// from the types alone. Only a subject that's a name, so there's nothing to evaluate.
		if ctor, is_ctor := v.pattern.v.(Pat_Ctor); is_ctor && !ctor.has_args && len(ctor.parts) > 0 && t.kind == .Named && t.info.kind == .Record {
			_, named := e.res.(Res_Local)
			bare := true
			for f in ctor.fields do if f.pattern != nil do bare = false
			if named && bare {
				same := (ctor.info == nil || ctor.info == t.info) && t.info.name == ctor.parts[len(ctor.parts) - 1]
				return lab_add(l, {op = .Const, kind = .Bool, value = same ? 1 : 0}), true
			}
		}
		// `shape is .Circle { r: 3 }`, which reads what's in it.
		if ctor, is_ctor := v.pattern.v.(Pat_Ctor); is_ctor && (ctor.has_fields || ctor.has_args) && !lab_is_tag_only(ctor) do return lab_is_match(l, v)
		id: int
		if lab_enum(t) || lab_union(t) {
			id = lab_tag(l, e) or_return
		} else if lab_char_type(t) {
			id = lab_char_value(l, e) or_return
		} else {
			id = lab_expr(l, e) or_return
		}
		return lab_is_test(l, t, id, v.pattern)
	}
	ctor, ok := v.pattern.v.(Pat_Ctor)
	if !ok do return 0, false
	if lab_is_by_match(t, e, ctor) do return lab_is_match(l, v)
	index := lab_union_index(t, ctor) or_return
	if lab_is_tag_only(ctor) do return lab_tag_test(l, e, index == 0)
	test, box, value: int
	if t.info == result_info {
		if !lab_result_type(t) do return 0, false
		box = lab_result_expr(l, e) or_return
		test = lab_result_part(l, e, index == 0 ? .Is_Ok : .Is_Err, box)
	} else {
		if lab_ref_option(t) {
			box = lab_ref_value(l, e) or_return
			test = lab_ref_present(l, e, box)
		} else {
			opt := lab_option(l, e) or_return
			test, value = opt.present, opt.value
		}
		if index == 1 do return 0, false
	}
	if len(ctor.args) != 1 do return 0, false
	// Only read a live payload. A retained reader result belongs to this
	// edge alone; the subject and earlier call arguments survive the join.
	payload := prune(t.args[index])
	if payload.kind == .Set || payload.kind == .Void do return 0, false
	slot := lab_join_slot(l, .Bool)
	miss := lab_add(l, {op = .Unless, a = test})
	start := len(l.temps)
	if t.info == result_info {
		value = lab_result_part(l, e, index == 0 ? .Value : .Error, box)
	} else if lab_ref_option(t) {
		value = lab_ref_get(l, e, box)
	} else if lab_bool_option(t) {
		value = lab_unwrap_bool(l, value)
	}
	if lab_enum(payload) || lab_union(payload) {
		value = lab_object_tag(l, payload, value, int(e.pos.line))
	}
	hit := lab_is_test(l, payload, value, ctor.args[0]) or_return
	lab_release(l, l.temps[start:])
	resize(&l.temps, start)
	lab_join_store(l, slot, hit, .Bool)
	l.fn.code[miss].target = len(l.fn.code)
	return lab_join_value(l, slot, .Bool), true
}

// Strictly, what the tests below don't read, as `r is Err(Duplicate { email: _ })` or `xs[1] is Ok(_)`, is what
// `match r { Err(Duplicate { email: _ }) => true, _ => false }` says, and lowered as that match is.
@(private = "file")
lab_is_by_match :: proc(t: ^Type, e: ^Expr, ctor: Pat_Ctor) -> bool {
	// So is an option of a union asked for one of its cases with fields, as s3's `.err() is Some(.SignatureDoesNotMatch { .. })`.
	if t.info == option_info && len(t.args) == 1 && lab_union(prune(t.args[0])) && !lab_is_tag_only(ctor) && len(ctor.args) == 1 {
		if payload, ctor_payload := ctor.args[0].v.(Pat_Ctor); ctor_payload && (payload.has_fields || payload.has_args) do return true
	}
	// And an option of what `lab_is_test` can't read a payload of: a `Result`, as a channel's `ran.recv() is Some(Ok(_))`, another option, a
	// record or a narrow number.
	if t.info == option_info && len(t.args) == 1 && !lab_is_tag_only(ctor) && len(ctor.args) == 1 {
		payload := prune(t.args[0])
		direct := lab_enum(payload) || lab_union(payload) || types_equal(payload, t_string) || lab_char_type(payload)
		if !direct && !lab_narrow_int(payload) do direct = lab_kind(payload) == .Bool || lab_kind(payload) == .I64
		if !direct do return true
	}
	if t.info != result_info || !lab_result_abi(t) do return false
	if _, index := e.v.(Index_Expr); index do return true
	if lab_is_tag_only(ctor) || len(ctor.args) != 1 do return false
	payload_pattern := ctor.args[0]
	#partial switch _ in payload_pattern.v {
	case Pat_Wild, Pat_Lit: return false
	}
	return true
}

@(private = "file")
lab_is_match :: proc(l: ^Lab_Lowering, v: Is_Expr) -> (result: int, success: bool) {
	e := v.value
	// In an assertion its subject is a piece, which has to be there still when the assertion fails, as a match's own isn't: so it's worked
	// out first and the match reads it.
	subject := e
	if l.assert_values != nil {
		id := lab_expr(l, e) or_return
		b := new(Binding)
		b.name, b.type, b.pos = "$is", lab_body_type(l, e), e.pos
		l.locals[b] = id
		subject = new(Expr)
		subject.pos, subject.end, subject.v, subject.type, subject.res = e.pos, e.end, Ident{name = b.name}, b.type, Res_Local{b}
	}
	yes, no := new(Expr), new(Expr)
	yes.pos, yes.end, yes.v, yes.type = e.pos, e.end, Bool_Lit{value = true}, t_bool
	no.pos, no.end, no.v, no.type = e.pos, e.end, Bool_Lit{value = false}, t_bool
	rest := new(Pattern)
	rest.pos, rest.end, rest.v = v.pattern.pos, v.pattern.end, Pat_Wild{}
	arms := make([]Match_Arm, 2)
	arms[0] = {pattern = v.pattern, body = yes}
	arms[1] = {pattern = rest, body = no}
	return lab_match_value(l, Match_Expr{subject = subject, arms = arms}, .Bool)
}

