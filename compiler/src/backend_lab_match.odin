package sloppy

// Named constants use the same discovery rules as ordinary reads. A
// retained string from a static must be released before either branch.
lab_match_literal :: proc(l: ^Lab_Lowering, e: ^Expr) -> (result: int, success: bool) {
	if _, named := e.res.(Res_Const); named {
		kind := lab_kind(lab_body_type(l, e))
		if kind != "str" && kind != "i64" do return 0, false
		return lab_expr(l, e)
	}
	if _, char := e.v.(Char_Lit); char do return lab_char_value(l, e)
	if _, text := e.v.(String_Lit); text do return lab_expr(l, e)
	literal_type := lab_body_type(l, e)
	if lab_kind(literal_type) != "i64" && !lab_narrow_int(literal_type) do return 0, false
	value := e
	unary, negative := e.v.(Unary)
	if negative {
		if unary.op != .Neg do return 0, false
		value = unary.value
	}
	lit, ok := value.v.(Int_Lit)
	if !ok do return 0, false
	// Parse the sign too: the magnitude of min(int) alone doesn't fit.
	n, parsed := lab_integer(lit.text, negative)
	if !parsed do return 0, false
	return lab_add(l, {op = "const", kind = "i64", value = n}), true
}

// Like || in lab_branch: any earlier hit skips the remaining tests and
// reaches the arm's guard. Only a miss on the last option skips the arm.
lab_match_test :: proc(l: ^Lab_Lowering, subject: int, p: ^Pattern, on_true: bool, info: ^Named_Info, final: bool) -> bool {
	if alt, ok := p.v.(Pat_Alt); ok {
		if len(alt.options) == 0 do return false
		start := len(l.fn.code)
		last := len(alt.options) - 1
		for option in alt.options[:last] do if !lab_match_test(l, subject, option, true, info, final) do return false
		mid := len(l.fn.code)
		if !lab_match_test(l, subject, alt.options[last], on_true, info, final) do return false
		if !on_true do lab_patch(l, start, mid)
		return true
	}
	id: int
	kind := l.fn.code[subject].kind
	temps := len(l.temps)
	if info != nil {
		ctor, ok := p.v.(Pat_Ctor)
		if !ok || len(ctor.parts) == 0 || ctor.info != nil && ctor.info != info ||
		   len(ctor.args) != 0 || len(ctor.fields) != 0 {
			return false
		}
		index := -1
		for variant, i in info.variants do if variant.name == ctor.parts[len(ctor.parts) - 1] do index = i
		if index < 0 do return false
		// Exhaustiveness is checked before lowering. A last unguarded
		// enum arm covers all remaining tags and has no failure edge.
		if final do return true
		id = lab_add(l, {op = "const", kind = "i64", value = i64(index)})
	} else if span, ok := p.v.(Pat_Range); ok {
		if kind != "i64" do return false
		lo, lo_ok := lab_match_literal(l, span.from)
		if !lo_ok || l.fn.code[lo].kind != kind do return false
		hi, hi_ok := lab_match_literal(l, span.to)
		if !hi_ok || l.fn.code[hi].kind != kind do return false
		// In an earlier alternative, missing the lower bound skips only
		// the upper test. In the last one, either miss skips the arm.
		ge := lab_add(l, {op = "ge", kind = "bool", a = subject, b = lo})
		miss := lab_add(l, {op = "unless", a = ge, target = -1})
		le := lab_add(l, {op = "le", kind = "bool", a = subject, b = hi})
		lab_add(l, {op = on_true ? "when" : "unless", a = le, target = -1})
		if on_true do l.fn.code[miss].target = len(l.fn.code)
		return true
	} else {
		lit, ok := p.v.(Pat_Lit)
		if !ok do return false
		if kind == "bool" {
			b, valid := lit.value.v.(Bool_Lit)
			if !valid do return false
			if !final do lab_add(l, {op = on_true == b.value ? "when" : "unless", a = subject, target = -1})
			return true
		}
		id, ok = lab_match_literal(l, lit.value)
		if !ok || l.fn.code[id].kind != kind do return false
	}
	test := lab_add(l, {op = kind == "str" ? "equal" : "eq", kind = "bool", a = subject, b = id})
	lab_release(l, l.temps[temps:])
	resize(&l.temps, temps)
	lab_add(l, {op = on_true ? "when" : "unless", a = test, target = -1})
	return true
}

// A tail match returns from each arm. Other matches must clean up the
// subject and any extracted payloads before rejoining their continuation.
// Keep explicit join edges: an arm can also break out of an enclosing loop.
Lab_Match_Join :: struct {
	slot, owned: int,
	present: int, // second slot for a scalar option, -1 for a single value
	kind: string,
	result_type: ^Type, // destination layout for a held Result or interface
	loop: ^Lab_Loop,
	jumps: [dynamic]int,
	falls: bool,
}

lab_match_arm :: proc(l: ^Lab_Lowering, join: ^Lab_Match_Join, body: ^Expr, last: bool) -> bool {
	if join == nil do return lab_return(l, body)
	if join.slot >= 0 {
		if res, call := body.res.(Res_Call); call && res.f.pkg == c.prelude && res.f.owner == nil && res.f.name == "panic" {
			return lab_return(l, body)
		}
		if arm, block := body.v.(Block_Expr); block {
			falls, ok := lab_sequence(l, arm.block, join.loop != nil ? join.loop : l.loop, false, join)
			if !ok || !falls do return ok
		} else if !lab_value_arm(l, join, body) do return false
	} else {
		stmt := Stmt{pos = body.pos, v = Expr_Stmt{body}}
		single := Block{stmts = {&stmt}}
		block := &single
		if arm, ok := body.v.(Block_Expr); ok do block = arm.block
		falls, ok := lab_sequence(l, block, join.loop, false)
		if !ok || !falls do return ok
	}
	lab_release(l, l.owned[join.owned:])
	join.falls = true
	if !last do append(&join.jumps, lab_add(l, {op = "jump"}))
	return true
}

lab_match_value :: proc(l: ^Lab_Lowering, v: Match_Expr, kind: string, present := -1, result_type: ^Type = nil) -> (result: int, success: bool) {
	// A subject or guard may finish its own expression. Older call arguments
	// must stay live across the match, including the failing edges.
	owned := len(l.owned)
	append(&l.owned, ..l.temps[:])
	clear(&l.temps)
	join := Lab_Match_Join{slot = lab_join_slot(l, kind), present = present, kind = kind, owned = len(l.owned), result_type = result_type, loop = l.loop}
	if !lab_match(l, v, &join) || !join.falls do return 0, false
	append(&l.temps, ..l.owned[owned:])
	resize(&l.owned, owned)
	return lab_join_value(l, join.slot, kind), true
}

lab_match :: proc(l: ^Lab_Lowering, v: Match_Expr, join: ^Lab_Match_Join) -> bool {
	defer if join != nil {
		for at in join.jumps do l.fn.code[at].target = len(l.fn.code)
		delete(join.jumps)
	}
	subject_type := lab_body_type(l, v.subject)
	// The ordinary walk already resolved conformance for this instance.
	// A folded match still evaluates and owns its subject through the arm.
	v := v
	for !l.early && len(v.arms) > 0 && l.gen.fc.lab_misses[v.arms[0].pattern] {
		v.arms = v.arms[1:]
	}
	if !l.early && len(v.arms) > 0 {
		if _, typed := v.arms[0].pattern.v.(Pat_Typed); typed do return lab_pattern_match(l, v, join)
	}
	if !l.early && len(v.arms) == 1 && v.arms[0].guard == nil {
		p := v.arms[0].pattern
		wild, any := p.v.(Pat_Wild)
		if any && !wild.failed {
			_, valid := lab_expr(l, v.subject)
			if !valid do return false
			owned := len(l.owned)
			defer resize(&l.owned, owned)
			append(&l.owned, ..l.temps[:])
			clear(&l.temps)
			return lab_match_arm(l, join, v.arms[0].body, true)
		}
	}
	if local, ok := v.subject.res.(Res_Local); ok && local.binding == l.gen.emitting.f.self_binding && lab_option_tag_self(l.gen.emitting) {
		return lab_pattern_match(l, v, join, l.locals[local.binding])
	}
	if lab_union(subject_type) || lab_pattern_record(subject_type) || lab_number_type(subject_type) || lab_string_wrapper(subject_type) ||
	   is_one_value(subject_type) ||
	   !l.early && (lab_enum(subject_type) || lab_list_item(subject_type) != "" || lab_float_type(subject_type) || is_decimal(subject_type) || lab_reply_set(subject_type)) ||
	   lab_option_type(subject_type) || lab_ref_option(subject_type) || lab_result_abi(subject_type) {
		return lab_pattern_match(l, v, join)
	}
	info: ^Named_Info
	subject: int
	ok: bool
	if lab_enum(subject_type) {
		info = subject_type.info
		subject, ok = lab_tag(l, v.subject)
	} else if lab_char_type(subject_type) {
		subject, ok = lab_char_value(l, v.subject)
	} else {
		subject, ok = lab_expr(l, v.subject)
	}
	if !ok || l.fn.code[subject].kind != "i64" && l.fn.code[subject].kind != "str" && l.fn.code[subject].kind != "bool" do return false
	// Keep the subject and any bases it borrows from through every test.
	// A guard ends its own expression, possibly before trying another arm.
	owned := len(l.owned)
	defer resize(&l.owned, owned)
	append(&l.owned, ..l.temps[:])
	clear(&l.temps)
	for arm, i in v.arms {
		start := len(l.fn.code)
		final := false
		if wild, catch_all := arm.pattern.v.(Pat_Wild); catch_all {
			final = arm.guard == nil
			if wild.failed || final && i != len(v.arms) - 1 do return false
		} else if _, bind := arm.pattern.v.(Pat_Bind); bind {
			// The subject and its owner survive the guard and selected arm.
			// An enum subject here is only its numeric tag, not the value.
			b := c.bindings[arm.pattern]
			if info != nil || b == nil || b.is_var || b.boxed || !types_equal(lab_binding_type(l, b), subject_type) do return false
			if lab_char_type(subject_type) {
				l.chars[b] = subject
			} else do l.locals[b] = subject
			final = arm.guard == nil
			if final && i != len(v.arms)-1 do return false
		} else if !l.early && l.gen.fc.lab_misses[arm.pattern] {
			continue
		} else {
			final = (info != nil || l.fn.code[subject].kind == "bool") && i == len(v.arms) - 1 && arm.guard == nil
			if !lab_match_test(l, subject, arm.pattern, false, info, final) do return false
		}
		if arm.guard != nil && !lab_branch(l, arm.guard, false) do return false
		end := len(l.fn.code)
		if !lab_match_arm(l, join, arm.body, final) do return false
		if final do return true
		lab_patch(l, start, end)
	}
	return false // No unconditional wildcard to cover the final miss.
}
